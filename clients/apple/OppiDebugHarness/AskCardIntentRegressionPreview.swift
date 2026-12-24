#if DEBUG
import UIKit

/// Parks the production Ask delay owner until the fixture releases it.
@MainActor
final class AskCardIntentRegressionSession {
    var pendingCount = 0 {
        didSet { onChange?() }
    }
    /// Runs after the delay registers or releases.
    var onChange: (() -> Void)?

    private var continuations: [CheckedContinuation<Void, Error>] = []

    private(set) lazy var autoAdvance: AskInlineAutoAdvanceController = {
        AskInlineAutoAdvanceController(wait: { [weak self] duration in
            guard let self else { return }
            try await self.hold(duration)
        })
    }()

    var delayState: String {
        pendingCount > 0 ? "Delay pending" : "Delay idle"
    }

    private func hold(_ duration: Duration) async throws {
        _ = duration
        pendingCount += 1
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    self.continuations.append(continuation)
                }
            } onCancel: {
                Task { @MainActor in
                    self.failOldest()
                }
            }
        } catch {
            pendingCount = continuations.count
            throw error
        }
        pendingCount = continuations.count
    }

    func releaseAll() {
        let items = continuations
        continuations.removeAll()
        pendingCount = 0
        items.forEach { $0.resume() }
    }

    private func failOldest() {
        guard !continuations.isEmpty else {
            pendingCount = 0
            return
        }
        continuations.removeFirst().resume(throwing: CancellationError())
        pendingCount = continuations.count
    }
}

/// Lane-local Ask delayed-advance fixture: a three-question single-select
/// Ask on the chat's composer (`ChatComposerOwner`), busy so the composer's
/// Ignore control shows, with a same-id replacement button.
final class AskCardIntentRegressionPreviewController: UIViewController {
    static let threeQuestionRequest = AskRequest(
        id: "ask-intent-regression",
        sessionId: "preview-session",
        questions: [
            AskQuestion(
                id: "q1",
                question: "Intent question one?",
                options: [
                    AskOption(value: "alpha", label: "Alpha"),
                    AskOption(value: "bravo", label: "Bravo"),
                ],
                multiSelect: false
            ),
            AskQuestion(
                id: "q2",
                question: "Intent question two?",
                options: [
                    AskOption(value: "charlie", label: "Charlie"),
                    AskOption(value: "delta", label: "Delta"),
                ],
                multiSelect: false
            ),
            AskQuestion(
                id: "q3",
                question: "Intent question three?",
                options: [
                    AskOption(value: "echo", label: "Echo"),
                    AskOption(value: "foxtrot", label: "Foxtrot"),
                ],
                multiSelect: false
            ),
        ],
        allowCustom: false,
        timeout: nil
    )

    static let replacementRequest = AskRequest(
        id: "ask-intent-regression",
        sessionId: "preview-session",
        questions: [
            AskQuestion(
                id: "only",
                question: "Intent replacement only?",
                options: [
                    AskOption(value: "zulu", label: "Zulu"),
                ],
                multiSelect: false
            ),
        ],
        allowCustom: false,
        timeout: nil
    )

    private let session = AskCardIntentRegressionSession()
    private let statusLabel = UILabel()
    private let delayLabel = UILabel()
    private let composer: PreviewComposerController

    init() {
        composer = PreviewComposerController(values: .init(
            isBusy: true,
            askRequest: Self.threeQuestionRequest,
            colors: ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        ))
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
        composer.autoAdvance = session.autoAdvance
        composer.onAskSubmit = { [weak self] _, _ in self?.setStatus("Submitted") }
        composer.onAskIgnore = { [weak self] _ in self?.setStatus("Ignored all") }
        session.onChange = { [weak self] in self?.showDelayState() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        let colors = composer.values.colors
        view.backgroundColor = colors.bg
        view.accessibilityIdentifier = "screenshot.ready"
        FeatureEducationTips.markPromptAnswered()

        let title = UILabel()
        title.text = "Ask intent regression"
        title.font = .preferredFont(forTextStyle: .headline)
        title.textColor = colors.fg
        for label in [statusLabel, delayLabel] {
            label.font = .preferredFont(forTextStyle: .caption1)
            label.textColor = colors.comment
        }
        statusLabel.accessibilityIdentifier = "ask.intent.status"
        delayLabel.accessibilityIdentifier = "ask.intent.delayState"
        setStatus("Waiting")
        showDelayState()
        let release = UIButton(configuration: .plain(), primaryAction: UIAction(title: "Release delay") { [weak self] _ in
            self?.session.releaseAll()
        })
        release.accessibilityIdentifier = "ask.intent.releaseDelay"
        let replace = UIButton(configuration: .plain(), primaryAction: UIAction(title: "Replace same-id content") { [weak self] _ in
            self?.composer.values.askRequest = Self.replacementRequest
            self?.setStatus("Replaced same id")
        })
        replace.accessibilityIdentifier = "ask.intent.replaceSameId"
        let header = UIStackView(arrangedSubviews: [title, statusLabel, delayLabel, release, replace])
        header.axis = .vertical
        header.alignment = .leading
        header.spacing = 12
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        addChild(composer)
        composer.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(composer.view)
        composer.didMove(toParent: self)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: safe.topAnchor, constant: 24),
            header.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            header.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -24),
            composer.view.topAnchor.constraint(greaterThanOrEqualTo: header.bottomAnchor, constant: 12),
            composer.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            composer.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            composer.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
    }

    private func setStatus(_ status: String) {
        statusLabel.text = status
    }

    private func showDelayState() {
        delayLabel.text = session.delayState
    }
}

/// An inline Ask card on the chat composer: one question with enough
/// options to exceed the screen's room so the card must scroll instead of
/// stretching the composer.
final class AskCardTallScrollPreviewController: UIViewController {
    static let tallRequest = AskRequest(
        id: "ask-tall-scroll",
        sessionId: "preview-session",
        questions: [
            AskQuestion(
                id: "tall",
                question: "Pick a path for this long inline Ask.",
                options: [
                    AskOption(value: "alpha", label: "Alpha", description: "First choice in a list tall enough to scroll."),
                    AskOption(value: "bravo", label: "Bravo", description: "Second choice, still above the fold on a phone."),
                    AskOption(value: "charlie", label: "Charlie", description: "Third choice pushes past the keyboard cap."),
                    AskOption(value: "delta", label: "Delta", description: "Fourth choice keeps the card growing."),
                    AskOption(value: "echo", label: "Echo", description: "Fifth choice is below the unfocused cap."),
                    AskOption(value: "foxtrot", label: "Foxtrot", description: "Sixth choice stays reachable by scrolling."),
                    AskOption(value: "golf", label: "Golf", description: "Seventh choice near the bottom of the list."),
                    AskOption(value: "omega", label: "Omega last option", description: "Last option the slot must scroll to."),
                ],
                multiSelect: false
            ),
        ],
        allowCustom: true,
        timeout: nil
    )

    private let composer: PreviewComposerController

    init() {
        composer = PreviewComposerController(values: .init(
            askRequest: Self.tallRequest,
            colors: ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        ))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        view.backgroundColor = composer.values.colors.bg
        view.accessibilityIdentifier = "screenshot.ready"
        FeatureEducationTips.markPromptAnswered()
        addChild(composer)
        composer.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(composer.view)
        composer.didMove(toParent: self)
        let safe = view.safeAreaLayoutGuide
        // The keyboard decides, never the top: a card still too tall for a moment must not come loose from it.
        let top = composer.view.topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor)
        top.priority = .defaultHigh
        NSLayoutConstraint.activate([
            top,
            composer.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            composer.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            composer.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -8),
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // As the chat says it: from the screen's top to the keyboard.
        composer.room = view.keyboardLayoutGuide.layoutFrame.minY - view.safeAreaInsets.top - 16
        composer.composer.roomMayHaveChanged()
    }
}

/// One single-choice question on the chat composer whose context is too long
/// for the screen (the card scrolls) and whose options each have a
/// detail page, as an agent comparing designs sends it. The status line names
/// what was sent.
final class AskCardOptionDetailPreviewController: UIViewController {
    static let request = AskRequest(
        id: "ask-option-detail-preview",
        sessionId: "preview-session",
        questions: [
            AskQuestion(
                id: "layout",
                question: "Which layout should the session list use on iPhone?",
                options: [
                    AskOption(
                        value: "compact",
                        label: "Compact rows",
                        description: "One line per session, most rows on screen",
                        detail: "## Compact rows\n\nOne line per session with a status dot."
                    ),
                    AskOption(
                        value: "cards",
                        label: "Cards with a preview",
                        description: "Two lines of the latest message under each title",
                        detail: "## Cards with a preview\n\nEach session is a card with its latest message."
                    ),
                    AskOption(
                        value: "grouped",
                        label: "Grouped by status",
                        description: "Needs you, Working, Done today, Earlier",
                        detail: "## Grouped by status\n\nSessions sort into four groups."
                    ),
                ],
                multiSelect: false,
                context: (1...8).map { index in
                    "Point \(index): some workspaces now hold **60+ sessions**, and finding the one that needs you takes scrolling. "
                        + "All three layouts keep today's swipe actions and search."
                }.joined(separator: "\n\n")
            ),
        ],
        allowCustom: true,
        timeout: nil
    )

    private let statusLabel = UILabel()
    private let composer: PreviewComposerController

    init() {
        composer = PreviewComposerController(values: .init(
            isBusy: true,
            askRequest: Self.request,
            colors: ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        ))
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
        composer.onAskSubmit = { [weak self] _, answers in
            let value: String
            switch answers["layout"] {
            case .single(let choice): value = choice
            case .multi(let choices): value = choices.sorted().joined(separator: ",")
            case .custom(let text): value = text
            case .remarked(let choices, let remark): value = "\(choices.sorted().joined(separator: ",")) \(remark)"
            case nil: value = "none"
            }
            self?.statusLabel.text = "Submitted \(value)"
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        let colors = composer.values.colors
        view.backgroundColor = colors.bg
        view.accessibilityIdentifier = "screenshot.ready"
        FeatureEducationTips.markPromptAnswered()

        statusLabel.text = "Waiting"
        statusLabel.font = .preferredFont(forTextStyle: .caption1)
        statusLabel.textColor = colors.comment
        statusLabel.accessibilityIdentifier = "ask.detail.status"
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)

        addChild(composer)
        composer.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(composer.view)
        composer.didMove(toParent: self)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: safe.topAnchor, constant: 24),
            statusLabel.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            composer.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            composer.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            composer.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Under the status line, which says what was sent.
        composer.room = view.keyboardLayoutGuide.layoutFrame.minY - statusLabel.frame.maxY - 12
        composer.composer.roomMayHaveChanged()
    }
}

/// A scrollable transcript over the chat composer with a pending multi-select
/// Ask, to fold the card and read the transcript above it. The transcript ends
/// where the composer begins, as the chat's timeline does, so the room the
/// folded card gives back shows as a taller transcript.
final class AskCardCollapsePreviewController: UIViewController {
    static let request = AskRequest(
        id: "ask-collapse-preview",
        sessionId: "preview-session",
        questions: [
            AskQuestion(
                id: "pursue",
                question: "Which should we pursue?",
                options: [
                    AskOption(value: "a", label: "A. Search pre-compaction text", description: "Small server fix, both engines"),
                    AskOption(value: "c", label: "C. .internal/INDEX.md", description: "Map of live docs, no code"),
                    AskOption(value: "d", label: "D. Expiring rules", description: "Replaces skill edits + cleanup schedules"),
                    AskOption(value: "e", label: "E. Night shift dreams the notes", description: "Nightly check of handoffs"),
                ],
                multiSelect: true
            ),
        ],
        allowCustom: true,
        timeout: nil
    )

    private static let transcript = (1...6).map { index in
        "Option \(index): a paragraph of the agent's reasoning that the owner wants to read before answering, long enough to wrap onto a second line."
    }.joined(separator: "\n\n") + "\n\nI'd do A, C, D and E. That's one small server fix and no new subsystem."

    private let composer: PreviewComposerController
    private let transcriptView = UIScrollView()
    private let transcriptLabel = UILabel()

    init() {
        composer = PreviewComposerController(values: .init(
            isBusy: true,
            askRequest: Self.request,
            colors: ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        ))
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        let colors = composer.values.colors
        view.backgroundColor = colors.bg
        view.accessibilityIdentifier = "screenshot.ready"
        FeatureEducationTips.markPromptAnswered()

        transcriptLabel.text = Self.transcript
        transcriptLabel.numberOfLines = 0
        transcriptLabel.font = .preferredFont(forTextStyle: .body)
        transcriptLabel.textColor = colors.fg
        transcriptLabel.translatesAutoresizingMaskIntoConstraints = false
        transcriptView.addSubview(transcriptLabel)
        // One element, so a test can read the frame the visible transcript gets.
        transcriptView.isAccessibilityElement = true
        transcriptView.accessibilityLabel = Self.transcript
        transcriptView.accessibilityIdentifier = "ask.collapse.transcript"
        transcriptView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(transcriptView)

        addChild(composer)
        composer.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(composer.view)
        composer.didMove(toParent: self)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            transcriptLabel.topAnchor.constraint(equalTo: transcriptView.contentLayoutGuide.topAnchor, constant: 12),
            transcriptLabel.bottomAnchor.constraint(equalTo: transcriptView.contentLayoutGuide.bottomAnchor, constant: -12),
            transcriptLabel.leadingAnchor.constraint(equalTo: transcriptView.frameLayoutGuide.leadingAnchor, constant: 16),
            transcriptLabel.trailingAnchor.constraint(equalTo: transcriptView.frameLayoutGuide.trailingAnchor, constant: -16),
            transcriptView.topAnchor.constraint(equalTo: safe.topAnchor),
            transcriptView.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            transcriptView.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            // The owner's own view is as tall as the bar; the preview's wrapper has no height of its own.
            transcriptView.bottomAnchor.constraint(equalTo: composer.composer.view.topAnchor),
            composer.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            composer.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            composer.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
    }
}
#endif
