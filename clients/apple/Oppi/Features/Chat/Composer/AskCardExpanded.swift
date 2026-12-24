import UIKit

/// Rules for the expanded Ask sheet.
@MainActor
enum AskCardExpanded {
    static let confirmationDismissTitle = "Close Details"

    /// An extension confirm request (one single-choice question with confirm
    /// and cancel values) gets pinned Confirm / Cancel / Close Details buttons
    /// instead of option rows.
    static func usesPinnedConfirmationActions(_ request: AskRequest) -> Bool {
        guard request.responseEncoding == .extensionConfirm,
              request.questions.count == 1,
              let question = request.questions.first,
              !question.multiSelect else { return false }
        let values = Set(question.options.map(\.value))
        return values.contains(ExtensionUIRequest.confirmValue)
            && values.contains(ExtensionUIRequest.cancelValue)
    }

    /// Keep the custom field in the footer chrome. Confirmation sheets already
    /// own that space for Confirm/Cancel.
    static func pinsCustomAnswerInBottomChrome(_ request: AskRequest) -> Bool {
        request.allowCustom && !usesPinnedConfirmationActions(request)
    }

    static func sheetDetentForCustomAnswerFocus(
        request: AskRequest,
        isCustomAnswerFocused: Bool
    ) -> UISheetPresentationController.Detent.Identifier? {
        guard isCustomAnswerFocused, pinsCustomAnswerInBottomChrome(request) else {
            return nil
        }
        return .large
    }

    static func dictationPrefix(for base: String) -> String {
        ComposerShared.dictationPrefix(for: base)
    }

    static func combinedDictationText(base: String, prefix: String, transcript: String) -> String {
        guard !transcript.isEmpty else { return base }
        return prefix + transcript
    }
}

/// Expanded sheet for an Ask request: the full question as Markdown, option
/// rows, and an optional typed answer pinned above the keyboard. Several
/// questions page with Back / Next. The inline card and this sheet share the
/// page and draft answers both ways, so collapsing keeps both.
///
/// ```
/// ┌──────────────────────────────────────┐
/// │ ‹ Back    Question 1 of 3         ⤡ │
/// ├──────────────────────────────────────┤
/// │ Headline                             │ scrolls
/// │ the asker's words in their frame     │
/// │ rows, or tiles side by side          │
/// ├──────────────────────────────────────┤
/// │ [🎤 Add a remark to Leaf…          ] │ where own words are taken
/// │ Decline   Skip                Send   │
/// └──────────────────────────────────────┘
/// ```
@MainActor
final class AskCardExpandedViewController: UIViewController, RouterModalContainer, LinksOpenAbove, UITextViewDelegate {
    var onDismissed: (() -> Void)?
    var onPageChange: ((Int) -> Void)?
    var onAnswersChange: (([String: AskAnswer]) -> Void)?
    var onSubmit: (([String: AskAnswer]) -> Void)?
    var onIgnoreAll: (() -> Void)?
    var voiceInputManager: VoiceInputManager?

    private var request: AskRequest?
    private var currentPage = 0
    private var answers: [String: AskAnswer] = [:]
    private var colors = ComposerThemeColors.placeholder
    private var reduceMotion = false
    private var resourceAccess = MarkdownResourceAccess.empty
    private weak var optionDetail: AskOptionDetailViewController?
    private var customTexts: [String: String] = [:]
    private var focusedQuestionId: String?
    private var suppressKeyboard = false
    private var keyboardLanguage: String?
    private var focusRequestID = 0
    /// Question currently receiving dictated custom text, its text before
    /// dictation, and the prefix (base plus separator) transcripts follow.
    private var dictationQuestionId: String?
    private var dictationBaseText = ""
    private var dictationPrefixText = ""
    private var builtRequest: AskRequest?
    private var builtPage: Int?

    private let header = UIView()
    private let backButton = UIButton(type: .system)
    private let titleLabel = UILabel()
    private let collapseButton = UIButton(type: .system)
    private let divider = UIView()
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let questionTitleLabel = UILabel()
    private let captionLabel = UILabel()
    private let contextView = AskContextView(density: .expanded)
    private let linkRow = AskLinkRowView()
    private let optionList = AskOptionListView(density: .expanded)

    private let bottomChrome = UIView()
    private let bottomDivider = UIView()
    private let customWrap = UIView()
    private let customHint = UILabel()
    private let customField = UIView()
    private let customPlaceholder = UILabel()
    private let customTextView = PastableUITextView()
    private var customTextHeight: NSLayoutConstraint?
    private let micButton = MicButtonChromeView()
    private let footerStack = UIStackView()
    private let declineButton = UIButton(type: .system)
    private let skipButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let sendButton = UIButton(type: .system)
    private let pinnedStack = UIStackView()
    private let closeDetailsButton = UIButton(type: .system)
    private let cancelConfirmButton = UIButton(type: .system)
    private let confirmButton = UIButton(type: .system)
    /// Pushes Cancel and Confirm trailing in the one-row layout; not in the
    /// stacked layout.
    private let pinnedSpacer = UIView()
    private var keyboardLanguageObservation: KeyboardLanguageResolver.Observation?

    override func viewDidLoad() {
        super.viewDidLoad()
        buildHierarchy()
        keyboardLanguageObservation = KeyboardLanguageResolver.shared.makeObserver(
            for: { [weak self] in self?.customTextView },
            onObserved: { [weak self] language, isInputModeChange in
                guard let self else { return }
                self.applyObservedKeyboardLanguage(
                    language,
                    previous: self.keyboardLanguage,
                    forcePrewarm: isInputModeChange
                )
            }
        )
        loadCustomTextsFromAnswers()
        applyChrome()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        suppressKeyboard = false
        cancelDictationIfNeeded()
        if isBeingDismissed || presentingViewController == nil, let onDismissed {
            self.onDismissed = nil
            onDismissed()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        fitContent()
        layoutPinnedActions()
    }

    /// The words and the tiles measure themselves at the sheet's width.
    private func fitContent() {
        let width = scrollView.bounds.width - AskStyle.pageEdge * 2
        guard width > 1 else { return }
        if !contextView.isHidden { contextView.fit(width: width) }
        optionList.fit(width: width)
    }

    /// Voice state is `@Observable`; reading it here re-runs this on every
    /// state, spectrum, and transcript change.
    override func updateProperties() {
        super.updateProperties()
        guard let manager = voiceInputManager else { return }
        _ = manager.state
        _ = manager.voiceSpectrum
        _ = manager.transcriptPresentationRevision
        // Live words reach the field only while the take records: once it finishes, the
        // field holds what the person sees and may edit, and the final text lands through
        // the take's hand-off, never over an edit made meanwhile.
        if let questionId = dictationQuestionId,
           let question = currentQuestion,
           question.id == questionId {
            if manager.isRecording,
               ComposerShared.ownsVoiceInput(manager, owner: .askCard) {
                applyDictationTranscript(manager.currentTranscript, for: questionId)
            } else {
                // A take that ends without a text hand-off (final text unchanged, or
                // none at all) still ends: repaint so its draft look cannot outlive it.
                applyCustomField(question: question)
            }
        }
        applyMic()
    }

    func apply(
        request: AskRequest,
        currentPage: Int,
        answers: [String: AskAnswer],
        colors: ComposerThemeColors,
        reduceMotion: Bool,
        resourceAccess: MarkdownResourceAccess = .empty
    ) {
        // A detail page belongs to the request it opened from; a replaced
        // request closes it, so its Choose cannot answer the new one.
        if let optionDetail, self.request?.id != request.id {
            Router.finish(optionDetail)
        }
        self.request = request
        self.currentPage = AskCard.clampedPage(currentPage, for: request)
        self.answers = answers
        self.colors = colors
        self.reduceMotion = reduceMotion
        self.resourceAccess = resourceAccess
        if isViewLoaded {
            applyChrome()
        }
    }

    // MARK: - Build

    private func buildHierarchy() {
        for view in [header, divider, scrollView, bottomChrome] {
            view.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(view)
        }

        var backConfig = UIButton.Configuration.plain()
        backConfig.title = "Back"
        backConfig.image = UIImage(systemName: "chevron.left")
        backConfig.imagePadding = 4
        backConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 8)
        backButton.configuration = backConfig
        backButton.addAction(UIAction { [weak self] _ in self?.navigateBack() }, for: .touchUpInside)

        titleLabel.font = AskStyle.pageTitle
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .center

        var collapseConfig = UIButton.Configuration.plain()
        collapseConfig.image = UIImage(systemName: "arrow.down.right.and.arrow.up.left")
        collapseConfig.contentInsets = .zero
        collapseButton.configuration = collapseConfig
        collapseButton.accessibilityLabel = "Collapse"
        collapseButton.accessibilityIdentifier = "ask.expanded.collapse"
        collapseButton.addAction(UIAction { [weak self] _ in self?.collapse() }, for: .touchUpInside)

        for view in [backButton, titleLabel, collapseButton] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        let side = AskCard.quietControlMinimumHitSize
        NSLayoutConstraint.activate([
            backButton.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            backButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            backButton.heightAnchor.constraint(equalToConstant: side),
            titleLabel.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: backButton.trailingAnchor, constant: 8),
            collapseButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -8),
            collapseButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            collapseButton.widthAnchor.constraint(equalToConstant: side),
            collapseButton.heightAnchor.constraint(equalToConstant: side),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: collapseButton.leadingAnchor, constant: -8),
            header.heightAnchor.constraint(equalToConstant: 56),
        ])

        scrollView.alwaysBounceVertical = true
        scrollView.keyboardDismissMode = .interactive
        scrollView.accessibilityIdentifier = "ask.approval.scroll"
        contentStack.axis = .vertical
        contentStack.alignment = .fill
        contentStack.spacing = AskStyle.sectionGap
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)
        optionList.onTap = { [weak self] option in
            guard let self, let question = self.currentQuestion else { return }
            self.selectOption(option, question: question)
        }
        optionList.onOpen = { [weak self] option in
            guard let self, let question = self.currentQuestion else { return }
            self.presentDetail(option, question: question)
        }
        questionTitleLabel.numberOfLines = 0
        captionLabel.numberOfLines = 0
        for view in [captionLabel, questionTitleLabel, contextView, linkRow, optionList] as [UIView] {
            contentStack.addArrangedSubview(view)
        }
        contentStack.setCustomSpacing(4, after: captionLabel)
        contentStack.setCustomSpacing(AskStyle.headlineToContext, after: questionTitleLabel)

        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: AskStyle.pageEdge),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -AskStyle.pageEdge),
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: AskStyle.pageTop),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -AskStyle.pageTop),
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
        ])

        buildBottomChrome()

        let hairline = 1 / max(traitCollection.displayScale, 1)
        // The Duo's vertical status rail takes a side of the safe area and swallows
        // touches; content pinned to the view's edge put Collapse and the options'
        // trailing ends under it.
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            header.topAnchor.constraint(equalTo: safe.topAnchor),
            divider.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            divider.topAnchor.constraint(equalTo: header.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: hairline),
            scrollView.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomChrome.topAnchor),
            bottomChrome.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            bottomChrome.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            // The custom answer stays above the keyboard, so a long option list
            // cannot scroll it out of reach.
            bottomChrome.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
    }

    private func buildBottomChrome() {
        for view in [bottomDivider, customWrap, footerStack, pinnedStack] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bottomChrome.addSubview(view)
        }

        let bodyFont = AskStyle.fieldText
        customPlaceholder.font = bodyFont
        customPlaceholder.isUserInteractionEnabled = false
        customTextView.delegate = self
        customTextView.backgroundColor = .clear
        customTextView.font = bodyFont
        customTextView.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        customTextView.textContainer.lineFragmentPadding = 0
        customTextView.isScrollEnabled = true
        customTextView.accessibilityIdentifier = "ask.input"
        customTextView.installKeyboardRestoreGesture()
        customTextView.setAllowKeyboardRestoreOnTap(true)
        customTextView.onCommandEnter = { [weak self] in
            Task { await self?.commitCustomFromKeyboard() }
        }
        customTextView.onKeyboardRestoreRequest = { [weak self] in
            self?.handleKeyboardRestoreRequest()
        }
        applyComposerInputTraits(to: customTextView, autocorrectionEnabled: true)
        let customHeight = customTextView.heightAnchor.constraint(equalToConstant: 36)
        customHeight.isActive = true
        customTextHeight = customHeight
        micButton.addAction(UIAction { [weak self] _ in
            Task { await self?.handleDictationTap() }
        }, for: .touchUpInside)
        micButton.accessibilityIdentifier = "ask.voiceInput"
        // The mic draws at 32 pt and takes touches across a 44 pt band; the
        // field's padding has room for the band, the row passes it through.
        micButton.minimumHitSide = AskCard.quietControlMinimumHitSize

        let inputRow = AskAnswerInputRow(arrangedSubviews: [micButton, customTextView])
        inputRow.axis = .horizontal
        inputRow.alignment = .bottom
        inputRow.spacing = 8
        inputRow.translatesAutoresizingMaskIntoConstraints = false
        customPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        customTextView.addSubview(customPlaceholder)
        customField.addSubview(inputRow)
        NSLayoutConstraint.activate([
            customPlaceholder.leadingAnchor.constraint(equalTo: customTextView.leadingAnchor),
            customPlaceholder.topAnchor.constraint(equalTo: customTextView.topAnchor, constant: 4),
            micButton.widthAnchor.constraint(equalToConstant: 32),
            micButton.heightAnchor.constraint(equalToConstant: 32),
            inputRow.leadingAnchor.constraint(equalTo: customField.leadingAnchor, constant: 12),
            inputRow.trailingAnchor.constraint(equalTo: customField.trailingAnchor, constant: -12),
            inputRow.topAnchor.constraint(equalTo: customField.topAnchor, constant: 7),
            inputRow.bottomAnchor.constraint(equalTo: customField.bottomAnchor, constant: -7),
            customField.heightAnchor.constraint(greaterThanOrEqualToConstant: 46),
        ])
        let customStack = UIStackView(arrangedSubviews: [customHint, customField])
        customStack.axis = .vertical
        customStack.spacing = 8
        customStack.translatesAutoresizingMaskIntoConstraints = false
        customWrap.addSubview(customStack)
        NSLayoutConstraint.activate([
            customStack.leadingAnchor.constraint(equalTo: customWrap.leadingAnchor, constant: AskStyle.pageEdge),
            customStack.trailingAnchor.constraint(equalTo: customWrap.trailingAnchor, constant: -AskStyle.pageEdge),
            customStack.topAnchor.constraint(equalTo: customWrap.topAnchor, constant: AskStyle.pageBarTop),
            customStack.bottomAnchor.constraint(equalTo: customWrap.bottomAnchor, constant: -4),
        ])

        declineButton.accessibilityIdentifier = "ask.expanded.decline"
        declineButton.addAction(UIAction { [weak self] _ in self?.declineAll() }, for: .touchUpInside)
        skipButton.accessibilityIdentifier = "ask.expanded.skip"
        skipButton.addAction(UIAction { [weak self] _ in self?.skipQuestion() }, for: .touchUpInside)
        nextButton.addAction(UIAction { [weak self] _ in self?.navigateForward() }, for: .touchUpInside)
        sendButton.addAction(UIAction { [weak self] _ in
            Task { await self?.sendCurrent() }
        }, for: .touchUpInside)
        let footerSpacer = UIView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footerStack.axis = .horizontal
        footerStack.alignment = .center
        footerStack.spacing = 20
        for view in [declineButton, skipButton, footerSpacer, nextButton, sendButton] as [UIView] {
            footerStack.addArrangedSubview(view)
        }

        closeDetailsButton.accessibilityHint = "Closes details without responding"
        closeDetailsButton.accessibilityIdentifier = "ask.confirmation.closeDetails"
        closeDetailsButton.addAction(UIAction { [weak self] _ in self?.collapse() }, for: .touchUpInside)
        cancelConfirmButton.accessibilityIdentifier = "ask.confirmation.cancel"
        cancelConfirmButton.addAction(UIAction { [weak self] _ in
            self?.submitPinnedConfirmation(value: ExtensionUIRequest.cancelValue)
        }, for: .touchUpInside)
        confirmButton.accessibilityIdentifier = "ask.confirmation.confirm"
        confirmButton.addAction(UIAction { [weak self] _ in
            self?.submitPinnedConfirmation(value: ExtensionUIRequest.confirmValue)
        }, for: .touchUpInside)
        pinnedSpacer.isUserInteractionEnabled = false
        pinnedSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pinnedStack.axis = .horizontal
        pinnedStack.alignment = .center
        pinnedStack.spacing = 10
        for view in [closeDetailsButton, pinnedSpacer, cancelConfirmButton, confirmButton] as [UIView] {
            pinnedStack.addArrangedSubview(view)
        }

        let hairline = 1 / max(traitCollection.displayScale, 1)
        let side = AskCard.quietControlMinimumHitSize
        NSLayoutConstraint.activate([
            bottomDivider.leadingAnchor.constraint(equalTo: bottomChrome.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: bottomChrome.trailingAnchor),
            bottomDivider.topAnchor.constraint(equalTo: bottomChrome.topAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: hairline),
            customWrap.leadingAnchor.constraint(equalTo: bottomChrome.leadingAnchor),
            customWrap.trailingAnchor.constraint(equalTo: bottomChrome.trailingAnchor),
            customWrap.topAnchor.constraint(equalTo: bottomDivider.bottomAnchor),
            footerStack.leadingAnchor.constraint(equalTo: bottomChrome.leadingAnchor, constant: AskStyle.pageEdge),
            footerStack.trailingAnchor.constraint(equalTo: bottomChrome.trailingAnchor, constant: -AskStyle.pageEdge),
            footerStack.topAnchor.constraint(equalTo: customWrap.bottomAnchor, constant: 6),
            footerStack.bottomAnchor.constraint(equalTo: bottomChrome.safeAreaLayoutGuide.bottomAnchor, constant: -6),
            pinnedStack.leadingAnchor.constraint(equalTo: bottomChrome.leadingAnchor, constant: AskStyle.pageEdge),
            pinnedStack.trailingAnchor.constraint(equalTo: bottomChrome.trailingAnchor, constant: -AskStyle.pageEdge),
            pinnedStack.topAnchor.constraint(equalTo: customWrap.bottomAnchor, constant: 10),
            pinnedStack.bottomAnchor.constraint(equalTo: bottomChrome.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            declineButton.heightAnchor.constraint(greaterThanOrEqualToConstant: side),
            skipButton.heightAnchor.constraint(greaterThanOrEqualToConstant: side),
            nextButton.heightAnchor.constraint(greaterThanOrEqualToConstant: side),
            sendButton.heightAnchor.constraint(greaterThanOrEqualToConstant: side),
            closeDetailsButton.heightAnchor.constraint(greaterThanOrEqualToConstant: side),
            cancelConfirmButton.heightAnchor.constraint(greaterThanOrEqualToConstant: side),
            confirmButton.heightAnchor.constraint(greaterThanOrEqualToConstant: side),
        ])
    }

    // MARK: - Derived state

    private var isSingleQuestionSingleSelect: Bool {
        guard let request else { return true }
        return request.questions.count == 1 && !request.questions[0].multiSelect
    }

    private var totalPages: Int {
        request.map(AskCard.pageCount(for:)) ?? 1
    }

    private var currentQuestion: AskQuestion? {
        guard let request, currentPage < request.questions.count else { return nil }
        return request.questions[currentPage]
    }

    private var isLastQuestionPage: Bool {
        guard let request else { return false }
        return !isSingleQuestionSingleSelect && currentPage == request.questions.count - 1
    }

    private var usesPinnedConfirmationActions: Bool {
        request.map(AskCardExpanded.usesPinnedConfirmationActions) ?? false
    }

    /// Whether a lone question's Send has something to send: a tap answer sends itself.
    private var showsSendForLoneQuestion: Bool {
        guard let request, let question = currentQuestion, let answer = answers[question.id] else { return false }
        return AskAnswerStyle.of(question, in: request, answer: answer) == .pick
    }

    // MARK: - Apply

    private func applyChrome() {
        guard let request else { return }
        view.backgroundColor = AskStyle.page(colors)
        bottomChrome.backgroundColor = AskStyle.page(colors)
        divider.backgroundColor = AskStyle.hairline(colors)
        bottomDivider.backgroundColor = AskStyle.hairline(colors)
        collapseButton.configuration?.baseForegroundColor = AskStyle.quiet(colors)
        titleLabel.textColor = AskStyle.quiet(colors)
        titleLabel.text = isSingleQuestionSingleSelect
            ? nil
            : "Question \(currentPage + 1) of \(request.questions.count)"
        titleLabel.setHiddenIfChanged(isSingleQuestionSingleSelect)
        backButton.setHiddenIfChanged(isSingleQuestionSingleSelect || currentPage == 0)
        backButton.configuration?.baseForegroundColor = AskStyle.accent(colors)

        linkRow.setHiddenIfChanged(request.link == nil)
        linkRow.apply(link: request.link, colors: colors)

        guard let question = currentQuestion else { return }
        // The first plain paragraph leads as a title, split the way the card splits it.
        let parts = AskCard.withContext(
            AskCard.inlineQuestionParts(for: question.question, title: question.title),
            of: question
        )
        if let title = parts.title {
            questionTitleLabel.attributedText = AskContextView.titleText(
                title,
                verbatim: parts.titleIsVerbatim,
                font: AskStyle.headline(.expanded, for: title),
                color: AskStyle.text(colors)
            )
            questionTitleLabel.accessibilityLabel = "Question: \(title)"
        } else {
            questionTitleLabel.attributedText = nil
        }
        questionTitleLabel.setHiddenIfChanged(parts.title == nil)
        contextView.setHiddenIfChanged(parts.body == nil)
        if let body = parts.body {
            contextView.apply(
                markdown: body,
                isAgents: request.responseEncoding == .ask,
                colors: colors,
                resourceAccess: resourceAccess
            )
        }
        captionLabel.font = AskStyle.caption
        captionLabel.textColor = AskStyle.quiet(colors)
        // Of several, the header says which one it is.
        captionLabel.text = request.questions.count > 1
            ? AskCardShared.selectionModeHint(for: question)
            : AskCard.caption(of: question, at: currentPage, in: request)
        captionLabel.setHiddenIfChanged(captionLabel.text == nil)
        let pageChanged = builtRequest?.id != request.id || builtPage != currentPage
        if builtRequest != request || builtPage != currentPage {
            fadeToNewPage()
            if pageChanged, builtPage != nil {
                scrollView.setContentOffset(.zero, animated: false)
            }
            builtRequest = request
            builtPage = currentPage
        }
        optionList.setHiddenIfChanged(question.options.isEmpty || usesPinnedConfirmationActions)
        optionList.apply(
            question: question,
            picks: answers[question.id]?.picks ?? [],
            style: AskAnswerStyle.of(question, in: request, answer: answers[question.id]),
            colors: colors,
            access: resourceAccess,
            isEnabled: true
        )
        fitContent()
        applyCustomField(question: question)
        applyFooterActions()
        applyMic()
    }

    private func fadeToNewPage() {
        if builtPage != nil, !reduceMotion {
            UIView.transition(
                with: contentStack,
                duration: 0.22,
                options: [.transitionCrossDissolve, .allowUserInteraction],
                animations: nil
            )
        }
    }

    private func applyCustomField(question: AskQuestion) {
        let show = request.map(AskCardExpanded.pinsCustomAnswerInBottomChrome) ?? false
        customWrap.setHiddenIfChanged(!show)
        let picks = answers[question.id]?.picks ?? []
        let remark = ComposerPolicy.askRemarkTitle(question: question, picks: picks)
        customHint.textColor = AskStyle.quiet(colors)
        customHint.font = AskStyle.caption
        customHint.text = remark.map { "Remark to \($0)" }
        customHint.setHiddenIfChanged(remark == nil || (customTexts[question.id] ?? "").isEmpty)
        customPlaceholder.text = ComposerPolicy.composerPlaceholder(
            askRequest: request, askQuestion: question, askPicks: picks,
            pendingReviewCommentCount: 0, isBusy: false, busyStreamingBehavior: .steer
        )
        customPlaceholder.textColor = AskStyle.quiet(colors)
        AskStyle.field(customField.layer, colors)
        let text = customTexts[question.id] ?? ""
        let draft = dictationQuestionId == question.id
            ? ComposerShared.draftPaint(
                manager: voiceInputManager,
                owner: .askCard,
                currentText: text
            )
            : ComposerShared.DraftPaint.none
        customTextView.applyStyledText(
            text,
            font: AskStyle.fieldText,
            baseColor: AskStyle.text(colors),
            volatileSuffixLength: draft.suffixLength,
            volatileColor: draft.foregroundColor(colors),
            volatileBackgroundColor: draft.backgroundColor(colors)
        )
        customPlaceholder.isHidden = !text.isEmpty
        customTextView.tintColor = AskStyle.accent(colors)
        if customTextView.isKeyboardSuppressed != suppressKeyboard {
            customTextView.setKeyboardSuppressed(suppressKeyboard)
        }
        let growth = ComposerInputMetrics.textViewGrowth(
            for: customTextView,
            fittingWidth: max(customTextView.bounds.width, 200),
            minHeight: 36,
            maxLines: 5
        )
        customTextHeight?.constant = growth.height
        customTextView.isScrollEnabled = growth.isScrollEnabled
    }

    private func applyFooterActions() {
        if usesPinnedConfirmationActions {
            footerStack.setHiddenIfChanged(true)
            pinnedStack.setHiddenIfChanged(false)
            closeDetailsButton.configuration = AskStyle.button(.quiet, title: AskCardExpanded.confirmationDismissTitle, colors)
            cancelConfirmButton.configuration = AskStyle.button(.normal, title: "Cancel", colors)
            confirmButton.configuration = AskStyle.button(.main, title: "Confirm", colors)
            layoutPinnedActions()
            return
        }
        footerStack.setHiddenIfChanged(false)
        pinnedStack.setHiddenIfChanged(true)

        let isSeveral = (request?.questions.count ?? 1) > 1
        declineButton.configuration = AskStyle.button(.quiet, title: "Decline", colors)
        skipButton.configuration = AskStyle.button(.quiet, title: isLastQuestionPage ? "Skip & Send" : "Skip", colors)
        skipButton.setHiddenIfChanged(!isSeveral)
        nextButton.setHiddenIfChanged(!isSeveral || isLastQuestionPage)
        nextButton.configuration = AskStyle.button(.main, title: "Next", colors)
        sendButton.setHiddenIfChanged(isSeveral ? !isLastQuestionPage : !showsSendForLoneQuestion)
        sendButton.configuration = AskStyle.button(.main, title: "Send", colors)
    }

    /// Confirm / Cancel / Close Details sit in one row when they fit and
    /// stack, Confirm first, when they do not.
    private func layoutPinnedActions() {
        guard usesPinnedConfirmationActions, !pinnedStack.isHidden else { return }
        let width = view.bounds.width
        guard width > 1 else { return }
        let needed = closeDetailsButton.intrinsicContentSize.width
            + cancelConfirmButton.intrinsicContentSize.width
            + confirmButton.intrinsicContentSize.width
            + 52
        let vertical = needed > width - AskStyle.pageEdge * 2
        guard vertical != (pinnedStack.axis == .vertical) else { return }
        let ordered: [UIView] = vertical
            ? [confirmButton, cancelConfirmButton, closeDetailsButton]
            : [closeDetailsButton, pinnedSpacer, cancelConfirmButton, confirmButton]
        pinnedStack.arrangedSubviews.forEach { pinnedStack.removeArrangedSubview($0) }
        // removeArrangedSubview keeps the view as a subview; drop the spacer
        // outright so the stacked layout has nothing but its buttons.
        pinnedSpacer.removeFromSuperview()
        ordered.forEach { pinnedStack.addArrangedSubview($0) }
        pinnedStack.axis = vertical ? .vertical : .horizontal
        pinnedStack.alignment = vertical ? .fill : .center
        pinnedStack.spacing = vertical ? 8 : 10
    }

    private func applyMic() {
        guard let manager = voiceInputManager else {
            micButton.setHiddenIfChanged(true)
            return
        }
        let owns = dictationQuestionId != nil && dictationQuestionId == currentQuestion?.id
        let presentation = owns
            ? ComposerShared.micButtonPresentation(for: manager, owner: .askCard)
            : ComposerShared.blockedMicButtonPresentation(for: manager)
        micButton.apply(presentation: presentation, accentColor: AskStyle.accent(colors), diameter: 32)
        micButton.isEnabled = presentation.isEnabled
        micButton.accessibilityLabel = presentation.accessibilityLabel
        micButton.accessibilityValue = presentation.accessibilityValue
        micButton.setHiddenIfChanged(false)
    }

    // MARK: - Actions

    /// Opens an option's detail page over the sheet, where the person may
    /// also choose it.
    private func presentDetail(_ option: AskOption, question: AskQuestion) {
        guard optionDetail == nil else { return }
        optionDetail = AskOptionDetailViewController.present(
            option: option,
            question: question,
            colors: colors,
            resourceAccess: resourceAccess,
            isSelected: { [weak self] option in
                guard let self else { return false }
                return self.answers[question.id]?.picks.contains(option.value) == true
            },
            from: self,
            onChoose: { [weak self] option in self?.selectOption(option, question: question, clears: false) }
        )
    }

    private func selectOption(_ option: AskOption, question: AskQuestion, clears: Bool = true) {
        if let link = request?.link, option.value == ExtensionUIRequest.confirmValue {
            // The person consented: open the page where the app cannot read it, then answer.
            AskLinkOpener.open(link, from: self)
        }
        guard let request else { return }
        let outcome = AskCardShared.handleOptionTap(
            option, question: question, in: request, clears: clears, answers: &answers
        )
        onAnswersChange?(answers)
        if outcome == .answered, request.questions.count == 1 {
            dismissAndSubmit()
            return
        }
        applyChrome()
    }

    private func declineAll() {
        AppHaptics.impact(style: .soft)
        cancelDictationIfNeeded()
        suppressKeyboard = false
        Router.finish(self)
        onIgnoreAll?()
    }

    /// Passes over one of several questions: an answer it had is left out.
    private func skipQuestion() {
        AppHaptics.impact(style: .soft)
        if let question = currentQuestion {
            cancelDictationIfNeeded(for: question.id)
            suppressKeyboard = false
            focusedQuestionId = nil
            answers[question.id] = nil
            customTexts[question.id] = ""
            onAnswersChange?(answers)
        }
        if isLastQuestionPage {
            Task { await sendCurrent() }
        } else {
            navigateForward()
        }
    }

    private func navigateForward() {
        Task {
            await finalizeDictationIfNeeded()
            suppressKeyboard = false
            focusedQuestionId = nil
            commitCustomTextIfNeeded()
            guard currentPage < totalPages - 1 else { return }
            setPage(currentPage + 1)
        }
    }

    private func navigateBack() {
        Task {
            await finalizeDictationIfNeeded()
            suppressKeyboard = false
            focusedQuestionId = nil
            guard currentPage > 0 else { return }
            setPage(currentPage - 1)
        }
    }

    private func setPage(_ page: Int) {
        currentPage = page
        onPageChange?(page)
        applyChrome()
    }

    private func collapse() {
        Task {
            await finalizeDictationIfNeeded()
            commitCustomTextIfNeeded()
            suppressKeyboard = false
            focusedQuestionId = nil
            Router.finish(self)
        }
    }

    private func sendCurrent() async {
        await finalizeDictationIfNeeded()
        commitCustomTextIfNeeded()
        suppressKeyboard = false
        dismissAndSubmit()
    }

    private func dismissAndSubmit() {
        Router.finish(self)
        onSubmit?(answers)
    }

    private func submitPinnedConfirmation(value: String) {
        guard let question = currentQuestion else { return }
        answers[question.id] = .single(value)
        onAnswersChange?(answers)
        suppressKeyboard = false
        focusedQuestionId = nil
        dismissAndSubmit()
    }

    // MARK: - Custom text

    /// The question's words as typed or dictated, beside its picks.
    private func commitCustomText(for question: AskQuestion) {
        answers[question.id] = AskAnswer(
            picks: answers[question.id]?.picks ?? [],
            words: customTexts[question.id],
            multiSelect: question.multiSelect
        )
        onAnswersChange?(answers)
    }

    private func commitCustomTextIfNeeded() {
        if let question = currentQuestion {
            commitCustomText(for: question)
        }
    }

    private func commitCustomFromKeyboard() async {
        await finalizeDictationIfNeeded()
        guard let question = currentQuestion else { return }
        commitCustomText(for: question)
        focusedQuestionId = nil
        if isSingleQuestionSingleSelect, answers[question.id] != nil {
            suppressKeyboard = false
            dismissAndSubmit()
        }
    }

    private func loadCustomTextsFromAnswers() {
        customTexts = answers.compactMapValues(\.words)
    }

    // MARK: - Dictation

    private func handleDictationTap() async {
        guard let question = currentQuestion, let manager = voiceInputManager else { return }
        guard ComposerShared.canControlVoiceInput(manager, owner: .askCard) else { return }
        switch ComposerShared.micTapAction(for: manager.state) {
        case .stop, .cancelPreparing:
            guard dictationQuestionId == question.id else { return }
            await finalizeDictationIfNeeded()
        case .start:
            await startDictation(for: question, manager: manager)
        case .ignore:
            break
        }
        applyChrome()
    }

    private func startDictation(for question: AskQuestion, manager: VoiceInputManager) async {
        let base = customTexts[question.id] ?? ""
        dictationQuestionId = question.id
        dictationBaseText = base
        revealCustomAnswerChrome(for: question.id)
        let resolvedLanguage = KeyboardLanguageResolver.shared.resolveForTake(
            responder: customTextView,
            in: view.window
        )
        if let resolvedLanguage {
            keyboardLanguage = resolvedLanguage
        }
        do {
            try await ComposerShared.startVoiceInput(
                manager: manager,
                keyboardLanguage: resolvedLanguage,
                owner: .askCard,
                baseText: base,
                getText: { [weak self] in self?.customTexts[question.id] ?? "" },
                setText: { [weak self] value in self?.setDictatedText(value, for: question.id) },
                setTextBeforeRecording: { [weak self] value in self?.dictationPrefixText = value ?? "" },
                setSuppressKeyboard: { [weak self] value in self?.suppressKeyboard = value },
                getFocusRequestID: { [weak self] in self?.focusRequestID ?? 0 },
                setFocusRequestID: { [weak self] value in
                    self?.focusRequestID = value
                    self?.customTextView.becomeFirstResponder()
                }
            )
        } catch {
            clearDictationState()
        }
    }

    private func applyDictationTranscript(_ transcript: String, for questionId: String) {
        guard dictationQuestionId == questionId else { return }
        setDictatedText(
            AskCardExpanded.combinedDictationText(
                base: dictationBaseText,
                prefix: dictationPrefixText,
                transcript: transcript
            ),
            for: questionId
        )
    }

    /// Puts dictated text in a question's answer field: live words, or the text a take
    /// hands back when it ends.
    private func setDictatedText(_ combined: String, for questionId: String) {
        guard combined != customTexts[questionId] else { return }
        customTexts[questionId] = combined
        if let question = request?.questions.first(where: { $0.id == questionId }) { commitCustomText(for: question) }
        if let question = currentQuestion {
            applyCustomField(question: question)
            applyFooterActions()
        }
    }

    private func finalizeDictationIfNeeded() async {
        guard let manager = voiceInputManager, let questionId = dictationQuestionId else { return }
        guard ComposerShared.ownsVoiceInput(manager, owner: .askCard) else { return }
        defer { clearDictationState() }
        if manager.isRecording {
            await ComposerShared.finishOwnedVoiceInputBeforeSubmit(
                manager: manager,
                owner: .askCard,
                setText: { [weak self] value in self?.setDictatedText(value, for: questionId) },
                getTextBeforeRecording: { [weak self] in self?.dictationPrefixText },
                setTextBeforeRecording: { [weak self] value in self?.dictationPrefixText = value ?? "" },
                setSuppressKeyboard: { [weak self] value in self?.suppressKeyboard = value }
            )
        } else if manager.isPreparing {
            await ComposerShared.cancelOwnedVoiceInput(
                manager: manager,
                owner: .askCard,
                setTextBeforeRecording: { [weak self] value in self?.dictationPrefixText = value ?? "" },
                setSuppressKeyboard: { [weak self] value in self?.suppressKeyboard = value }
            )
        }
    }

    private func cancelDictationIfNeeded(for questionId: String? = nil) {
        guard let manager = voiceInputManager, let activeQuestionId = dictationQuestionId else { return }
        if let questionId, activeQuestionId != questionId { return }
        clearDictationState()
        Task { [self] in
            await ComposerShared.cancelOwnedVoiceInput(
                manager: manager,
                owner: .askCard,
                setTextBeforeRecording: { [weak self] value in self?.dictationPrefixText = value ?? "" },
                setSuppressKeyboard: { _ in }
            )
        }
    }

    private func clearDictationState() {
        dictationQuestionId = nil
        dictationBaseText = ""
        dictationPrefixText = ""
    }

    /// Focusing or dictating a custom answer lifts the sheet to its large
    /// detent so the field and keyboard both fit.
    private func revealCustomAnswerChrome(for questionId: String) {
        focusedQuestionId = questionId
        if let request, AskCardExpanded.sheetDetentForCustomAnswerFocus(
            request: request,
            isCustomAnswerFocused: true
        ) != nil {
            Router.selectSheetDetent(.large, of: self)
        }
        applyChrome()
    }

    private func handleKeyboardRestoreRequest() {
        suppressKeyboard = false
        updateKeyboardLanguage()
        guard dictationQuestionId != nil else { return }
        Task { await finalizeDictationIfNeeded() }
    }

    private func updateKeyboardLanguage(forcePrewarm: Bool = false) {
        let previous = keyboardLanguage
        guard let language = KeyboardLanguageResolver.shared.observe(responder: customTextView) else {
            return
        }
        applyObservedKeyboardLanguage(language, previous: previous, forcePrewarm: forcePrewarm)
    }

    private func applyObservedKeyboardLanguage(_ language: String, previous: String?, forcePrewarm: Bool) {
        keyboardLanguage = language
        guard forcePrewarm || language != previous,
              let manager = voiceInputManager else { return }
        Task {
            await manager.prewarm(keyboardLanguage: language, source: "ask_card_keyboard_change")
        }
    }

    // MARK: - UITextViewDelegate

    func textViewDidChange(_ textView: UITextView) {
        guard let question = currentQuestion else { return }
        let newValue = textView.text ?? ""
        customTexts[question.id] = newValue
        customPlaceholder.isHidden = !newValue.isEmpty
        commitCustomText(for: question)
        applyCustomField(question: question)
        applyFooterActions()
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        guard let question = currentQuestion else { return }
        revealCustomAnswerChrome(for: question.id)
        updateKeyboardLanguage()
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        guard focusedQuestionId == currentQuestion?.id else { return }
        focusedQuestionId = nil
        applyChrome()
    }
}

/// Answer row that does not clip its children's touch bands (the mic's band
/// reaches past the row's height) to its own bounds.
private final class AskAnswerInputRow: UIStackView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) || arrangedSubviews.contains { view in
            !view.isHidden && view.point(inside: convert(point, to: view), with: event)
        }
    }
}
