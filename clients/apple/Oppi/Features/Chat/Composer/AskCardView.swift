import UIKit

// MARK: - Card view

/// What the inline Ask card draws. `AskCardViewController` owns the rules
/// (submission, paging, auto-advance) and hands the view this snapshot.
struct AskCardViewState {
    var request: AskRequest
    var page: Int
    /// With what is typed in the field as the active question's words.
    var answers: [String: AskAnswer]
    var isSubmitted: Bool
    /// Why the last answer didn't go through, in words for the person.
    var failure: String?
    var colors: ComposerThemeColors
    var reduceMotion: Bool
    /// Folded to the one-line bar. Only the card's chrome changes: answers,
    /// page, and every row stay as they were.
    var isCollapsed = false
    /// Resolves images, files and links in the question.
    var resourceAccess: MarkdownResourceAccess = .empty

    var question: AskQuestion? {
        page < request.questions.count ? request.questions[page] : nil
    }

    var isLastPage: Bool { page == request.questions.count - 1 }
}

/// The inline Ask card, one surface with the composer's field under it:
///
/// ```
/// │ Question · 2m ago              ⌄  ⤢ │ ┐
/// │ Headline                             │ │
/// │ ┌ From the agent ──────────────┐    │ │ scrolls once the card fills
/// │ └──────────────────────────────┘    │ │ the room there is
/// │ rows, or tiles side by side          │ ┘
/// │ Decline          • ○          Skip   │ always in reach
/// ├──────────────────────────────────────┤
/// ```
///
/// Folded (`AskCardViewState.isCollapsed`) it is one 44 pt button over the field: a question
/// icon, the question on one line, and a chevron. The rows are hidden, never rebuilt, so
/// nothing the person picked is lost.
@MainActor
final class AskCardView: UIView, UIScrollViewDelegate {
    var onOptionTap: ((AskOption, AskQuestion) -> Void)?
    /// An option's file or details page was asked for.
    var onOptionDetail: ((AskOption, AskQuestion) -> Void)?
    /// The whole request is refused.
    var onDecline: (() -> Void)?
    /// One of several questions is passed over.
    var onSkip: (() -> Void)?
    var onExpand: (() -> Void)?
    /// The headline, the chevron, or the folded bar asked to fold or unfold the card.
    var onToggleCollapse: (() -> Void)?
    var onSelectPage: ((Int) -> Void)?
    /// The card's natural height changed; the slot caps it.
    var onHeightChange: (() -> Void)?

    let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let tipHost = FeatureEducationTipHostView(
        descriptor: FeatureEducationTips.answerPrompt,
        insets: NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
    )
    private let captionRow = UIView()
    private let captionLabel = UILabel()
    private let headlineRow = UIView()
    private let headlineLabel = UILabel()
    private let contextView = AskContextView(density: .inline)
    private let expandButton = UIButton(type: .system)
    private let collapseButton = UIButton(type: .system)
    private let collapsedBar = UIButton(type: .system)
    private let collapsedContent = UIStackView()
    private let collapsedIcon = UIImageView()
    private let collapsedLabel = UILabel()
    private let collapsedChevron = UIImageView()
    private var collapsedBarHeight: NSLayoutConstraint?
    private let linkRow = AskLinkRowView()
    private let commandPreview = AskCommandPreviewView()
    private let optionList = AskOptionListView(density: .inline)
    private let topEdge = UIView()
    private let footerEdge = UIView()
    private let bottomEdge = UIView()
    private let footer = UIStackView()
    private let statusLabel = UILabel()
    private let footerRow = UIStackView()
    private let declineButton = UIButton(type: .system)
    private let pagerDots = UIStackView()
    private let skipButton = UIButton(type: .system)
    /// Holds Decline at its edge where nothing stands across from it.
    private let loneSpacer = UIView()

    private var pageButtons: [UIButton] = []
    private var state: AskCardViewState?
    private var builtRequest: AskRequest?
    private var builtPage: Int?
    private var lastReportedHeight: CGFloat = -1
    private var lastLayoutWidth: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        buildHierarchy()
        tipHost.onHeightChange = { [weak self] in self?.reportHeightIfNeeded() }
        contextView.onHeightChange = { [weak self] in self?.reportHeightIfNeeded() }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (card: Self, _) in
            card.rebuild()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            tipHost.start()
        } else {
            tipHost.stop()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Settle the scroll view's content size before deciding whether it scrolls.
        scrollView.layoutIfNeeded()
        updateScrollEdges()
        if abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            reportHeightIfNeeded()
        }
    }

    // MARK: Build

    private func buildHierarchy() {
        scrollView.accessibilityIdentifier = "chat.ask.scroll"
        scrollView.delegate = self
        scrollView.alwaysBounceVertical = false
        // A tall card leaves no chat to drag the keyboard away by.
        scrollView.keyboardDismissMode = .interactive
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.keepsContentOutOfEnclosingEdgeEffects()
        scrollView.backgroundColor = .clear
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.alignment = .fill
        contentStack.spacing = AskStyle.sectionGap
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        buildCaption()
        buildHeadline()
        optionList.onTap = { [weak self] option in
            guard let self, let question = self.state?.question else { return }
            self.onOptionTap?(option, question)
        }
        optionList.onOpen = { [weak self] option in
            guard let self, let question = self.state?.question else { return }
            self.onOptionDetail?(option, question)
        }
        for view in [tipHost, captionRow, headlineRow, contextView, linkRow, commandPreview, optionList] as [UIView] {
            contentStack.addArrangedSubview(view)
        }
        contentStack.setCustomSpacing(0, after: tipHost)
        contentStack.setCustomSpacing(0, after: captionRow)
        contentStack.setCustomSpacing(AskStyle.headlineToContext, after: headlineRow)

        buildFooter()
        for edge in [topEdge, footerEdge, bottomEdge] {
            edge.translatesAutoresizingMaskIntoConstraints = false
            edge.isUserInteractionEnabled = false
            addSubview(edge)
        }
        topEdge.alpha = 0
        footerEdge.alpha = 0
        buildCollapsedBar()

        let side = AskStyle.edge
        let hairline = 1 / max(traitCollection.displayScale, 1)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footer.topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: side),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -side),
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: AskStyle.captionTop),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            topEdge.topAnchor.constraint(equalTo: topAnchor),
            footerEdge.bottomAnchor.constraint(equalTo: footer.topAnchor),
            bottomEdge.bottomAnchor.constraint(equalTo: bottomAnchor),
        ] + [topEdge, footerEdge, bottomEdge].flatMap { edge in
            [
                edge.leadingAnchor.constraint(equalTo: leadingAnchor),
                edge.trailingAnchor.constraint(equalTo: trailingAnchor),
                edge.heightAnchor.constraint(equalToConstant: hairline),
            ]
        })
    }

    /// The small line over the headline with the collapse and expand controls after it. Their
    /// 44 pt squares reach out of the line, where `hitTest` gives them the touch.
    private func buildCaption() {
        captionLabel.numberOfLines = 0
        captionLabel.accessibilityIdentifier = "ask.caption"
        func configure(_ button: UIButton, symbol: String, action: @escaping () -> Void) {
            var config = UIButton.Configuration.plain()
            config.image = UIImage(
                systemName: symbol,
                withConfiguration: UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
            )
            config.contentInsets = .zero
            button.configuration = config
            button.addAction(UIAction { _ in action() }, for: .touchUpInside)
            // Past this size the two glyphs outgrow their side-by-side squares and touch.
            button.maximumContentSizeCategory = .accessibilityLarge
        }
        configure(collapseButton, symbol: "chevron.down") { [weak self] in self?.onToggleCollapse?() }
        collapseButton.accessibilityLabel = "Collapse question"
        collapseButton.accessibilityValue = "Expanded"
        collapseButton.accessibilityHint = "Shrinks the question to one line so you can read the conversation"
        collapseButton.accessibilityIdentifier = AskCard.collapseAccessibilityIdentifier
        configure(expandButton, symbol: "arrow.up.left.and.arrow.down.right") { [weak self] in self?.onExpand?() }
        expandButton.accessibilityLabel = "Expand ask request"
        expandButton.accessibilityHint = "Opens the complete question and details"
        expandButton.accessibilityIdentifier = "ask.expand"

        for view in [captionLabel, collapseButton, expandButton] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            captionRow.addSubview(view)
        }
        let side = AskCard.quietControlMinimumHitSize
        NSLayoutConstraint.activate([
            captionRow.heightAnchor.constraint(greaterThanOrEqualToConstant: AskStyle.captionHeight),
            captionLabel.leadingAnchor.constraint(equalTo: captionRow.leadingAnchor),
            captionLabel.centerYAnchor.constraint(equalTo: captionRow.centerYAnchor),
            captionLabel.topAnchor.constraint(greaterThanOrEqualTo: captionRow.topAnchor, constant: 4),
            captionLabel.trailingAnchor.constraint(equalTo: collapseButton.leadingAnchor),
            // Its glyph ends at the card's edge.
            expandButton.trailingAnchor.constraint(equalTo: captionRow.trailingAnchor, constant: 14),
            expandButton.centerYAnchor.constraint(equalTo: captionRow.topAnchor, constant: AskStyle.captionHeight / 2),
            collapseButton.trailingAnchor.constraint(equalTo: expandButton.leadingAnchor),
            collapseButton.centerYAnchor.constraint(equalTo: expandButton.centerYAnchor),
        ] + [expandButton, collapseButton].flatMap { button in
            [
                button.widthAnchor.constraint(equalToConstant: side),
                button.heightAnchor.constraint(equalToConstant: side),
            ]
        })
    }

    /// A tap on the headline folds the card too; the words under it stay inert, so a tap meant
    /// to read more never folds it.
    private func buildHeadline() {
        headlineLabel.numberOfLines = 0
        headlineLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        headlineLabel.translatesAutoresizingMaskIntoConstraints = false
        headlineRow.addSubview(headlineLabel)
        NSLayoutConstraint.activate([
            headlineLabel.leadingAnchor.constraint(equalTo: headlineRow.leadingAnchor),
            headlineLabel.trailingAnchor.constraint(equalTo: headlineRow.trailingAnchor),
            headlineLabel.topAnchor.constraint(equalTo: headlineRow.topAnchor),
            headlineLabel.bottomAnchor.constraint(equalTo: headlineRow.bottomAnchor),
        ])
        headlineRow.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(headerTapped)))
    }

    @objc private func headerTapped() {
        onToggleCollapse?()
    }

    /// The caption's controls reach past their row. A touch anywhere in the visible part of a
    /// square is that control's.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if isUserInteractionEnabled, !isHidden, alpha > 0.01, collapsedBar.isHidden,
           scrollView.point(inside: convert(point, to: scrollView), with: event),
           !tipHost.point(inside: convert(point, to: tipHost), with: event) {
            for control in [collapseButton, expandButton] where !control.isHidden && control.isEnabled {
                if control.point(inside: convert(point, to: control), with: event) { return control }
            }
        }
        return super.hitTest(point, with: event)
    }

    /// The folded bar: one native button holding the icon, the question on one
    /// line, and the chevron. It sits over the whole card while folded.
    private func buildCollapsedBar() {
        collapsedBar.configuration = .plain()
        collapsedBar.configuration?.contentInsets = .zero
        collapsedBar.configurationUpdateHandler = { [weak self] button in
            self?.collapsedContent.alpha = button.isHighlighted ? 0.55 : 1
        }
        collapsedBar.accessibilityIdentifier = AskCard.collapsedBarAccessibilityIdentifier
        collapsedBar.accessibilityValue = "Collapsed"
        collapsedBar.accessibilityHint = "Expands the question and its options"
        collapsedBar.addAction(UIAction { [weak self] _ in self?.onToggleCollapse?() }, for: .touchUpInside)
        collapsedBar.isHidden = true
        collapsedBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(collapsedBar)

        collapsedIcon.image = UIImage(
            systemName: "questionmark.circle",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)
        )
        collapsedChevron.image = UIImage(
            systemName: "chevron.up",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
        )
        collapsedLabel.numberOfLines = 1
        collapsedLabel.lineBreakMode = .byTruncatingTail
        collapsedLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for glyph in [collapsedIcon, collapsedChevron] {
            glyph.contentMode = .center
            glyph.setContentHuggingPriority(.required, for: .horizontal)
            glyph.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        collapsedContent.axis = .horizontal
        collapsedContent.alignment = .center
        collapsedContent.spacing = AskStyle.foldedGap
        for view in [collapsedIcon, collapsedLabel, collapsedChevron] as [UIView] {
            collapsedContent.addArrangedSubview(view)
        }
        // The button takes the touch; its content only draws.
        collapsedContent.isUserInteractionEnabled = false
        collapsedContent.translatesAutoresizingMaskIntoConstraints = false
        collapsedBar.addSubview(collapsedContent)

        let height = collapsedBar.heightAnchor.constraint(equalToConstant: AskCard.quietControlMinimumHitSize)
        collapsedBarHeight = height
        NSLayoutConstraint.activate([
            collapsedBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            collapsedBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            collapsedBar.topAnchor.constraint(equalTo: topAnchor),
            height,
            collapsedContent.leadingAnchor.constraint(equalTo: collapsedBar.leadingAnchor, constant: AskStyle.edge),
            collapsedContent.trailingAnchor.constraint(equalTo: collapsedBar.trailingAnchor, constant: -AskStyle.edge),
            collapsedContent.centerYAnchor.constraint(equalTo: collapsedBar.centerYAnchor),
        ])
    }

    private func buildFooter() {
        statusLabel.numberOfLines = 0
        statusLabel.accessibilityIdentifier = "ask.status"

        declineButton.accessibilityIdentifier = AskCard.declineAccessibilityIdentifier
        declineButton.addAction(UIAction { [weak self] _ in self?.onDecline?() }, for: .touchUpInside)
        skipButton.accessibilityIdentifier = AskCard.ignoreAccessibilityIdentifier
        skipButton.addAction(UIAction { [weak self] _ in self?.onSkip?() }, for: .touchUpInside)
        for button in [declineButton, skipButton] {
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            NSLayoutConstraint.activate([
                button.heightAnchor.constraint(greaterThanOrEqualToConstant: AskCard.quietControlMinimumHitSize),
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: AskCard.quietControlMinimumHitSize),
            ])
        }
        footerRow.alignment = .center
        footerRow.distribution = .equalSpacing
        for view in [declineButton, pagerDots, skipButton, loneSpacer] as [UIView] { footerRow.addArrangedSubview(view) }
        loneSpacer.widthAnchor.constraint(equalToConstant: 0).isActive = true
        declineButton.contentHorizontalAlignment = .leading
        skipButton.contentHorizontalAlignment = .trailing

        footer.axis = .vertical
        footer.isLayoutMarginsRelativeArrangement = true
        footer.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: 0, leading: AskStyle.edge, bottom: 0, trailing: AskStyle.edge
        )
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.addArrangedSubview(statusLabel)
        footer.addArrangedSubview(footerRow)
        addSubview(footer)
    }

    // MARK: Apply

    func apply(_ next: AskCardViewState) {
        let pageChanged = builtRequest?.id != next.request.id || builtPage != next.page
        let structureChanged = builtRequest != next.request || builtPage != next.page
        let hadPage = builtPage != nil
        state = next
        if structureChanged {
            rebuild()
            if pageChanged {
                scrollView.setContentOffset(.zero, animated: false)
                if hadPage, !next.reduceMotion {
                    UIView.transition(
                        with: contentStack,
                        duration: 0.2,
                        options: [.transitionCrossDissolve, .allowUserInteraction],
                        animations: nil
                    )
                }
            }
        } else {
            update()
        }
    }

    /// Natural height at `width`: everything there is to read, and the footer.
    func preferredHeight(for width: CGFloat) -> CGFloat {
        guard width > 1 else { return 0 }
        if state?.isCollapsed == true { return collapsedBarHeight?.constant ?? AskCard.quietControlMinimumHitSize }
        let contentWidth = width - AskStyle.edge * 2
        optionList.fit(width: contentWidth)
        fitFooter(width: contentWidth)
        func height(of view: UIView, width: CGFloat) -> CGFloat {
            view.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
        }
        let content = contextView.measure(atWidth: contentWidth) { height(of: contentStack, width: contentWidth) }
        return ceil(AskStyle.captionTop + content + height(of: footer, width: width))
    }

    /// Side by side while they fit; at the largest text sizes one under the other.
    private func fitFooter(width: CGFloat) {
        let shown = [declineButton, pagerDots, skipButton].filter { !$0.isHidden }
        let needed = shown.reduce(CGFloat(shown.count - 1) * AskStyle.answerGap) {
            $0 + $1.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width
        }
        let axis: NSLayoutConstraint.Axis = needed <= width ? .horizontal : .vertical
        if footerRow.axis != axis { footerRow.axis = axis }
    }

    /// Rebuilds the pager for a new request or page; everything else updates in place.
    private func rebuild() {
        guard let state else { return }
        builtRequest = state.request
        builtPage = state.page
        pageButtons.forEach { $0.removeFromSuperview() }
        pageButtons = []
        let total = AskCard.pageCount(for: state.request)
        if state.request.questions.count > 1, total <= 4 {
            for index in 0..<total {
                let button = makePageButton(index: index, total: total)
                pagerDots.addArrangedSubview(button)
                pageButtons.append(button)
            }
        }
        update()
    }

    private func makePageButton(index: Int, total: Int) -> UIButton {
        let button = UIButton(type: .custom)
        let dot = UIView()
        dot.isUserInteractionEnabled = false
        dot.layer.cornerRadius = AskStyle.dotSide / 2
        dot.tag = 1
        dot.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(dot)
        let side = AskCard.quietControlMinimumHitSize
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: side),
            button.heightAnchor.constraint(equalToConstant: side),
            dot.widthAnchor.constraint(equalToConstant: AskStyle.dotSide),
            dot.heightAnchor.constraint(equalToConstant: AskStyle.dotSide),
            dot.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            dot.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
        button.accessibilityLabel = "Question \(index + 1) of \(total)"
        button.accessibilityIdentifier = AskCard.pageAccessibilityIdentifier(index)
        button.addAction(UIAction { [weak self] _ in self?.onSelectPage?(index) }, for: .touchUpInside)
        return button
    }

    private func update() {
        guard let state else { return }
        let colors = state.colors
        for edge in [topEdge, footerEdge, bottomEdge] { edge.backgroundColor = AskStyle.hairline(colors) }

        linkRow.setHiddenIfChanged(state.request.link == nil)
        linkRow.apply(link: state.request.link, colors: colors)
        if let question = state.question {
            applyQuestion(question, state: state)
            optionList.setHiddenIfChanged(question.options.isEmpty)
            optionList.apply(
                question: question,
                picks: state.answers[question.id]?.picks ?? [],
                style: AskAnswerStyle.of(question, in: state.request, answer: state.answers[question.id]),
                colors: colors,
                access: state.resourceAccess,
                isEnabled: !state.isSubmitted
            )
        }
        applyFooter(state)
        applyCollapsed(state)
        setNeedsLayout()
        reportHeightIfNeeded()
    }

    /// Swaps the open card for the folded bar. Nothing is rebuilt: the rows,
    /// page, and answers sit hidden behind the bar exactly as they were.
    private func applyCollapsed(_ state: AskCardViewState) {
        let collapsed = state.isCollapsed
        let colors = state.colors
        // Plain `isHidden`, not `setHiddenIfChanged`: the swap rides the
        // cross-dissolve `AskCardViewController` wraps around a toggle.
        for view in [scrollView, footer, topEdge, footerEdge] as [UIView] where view.isHidden != collapsed {
            view.isHidden = collapsed
        }
        if collapsedBar.isHidden == collapsed { collapsedBar.isHidden = !collapsed }
        for button in [collapseButton, expandButton] { button.configuration?.baseForegroundColor = AskStyle.quiet(colors) }
        // Set here, not left to the label's own Dynamic Type update, so the
        // height below measures the current text size during a size change.
        collapsedLabel.font = AskStyle.foldedTitle

        let title = state.question.map {
            AskCard.collapsedTitle(for: $0, encoding: state.request.responseEncoding)
        } ?? "Review this request."
        collapsedLabel.text = title
        collapsedLabel.textColor = AskStyle.text(colors)
        collapsedIcon.tintColor = AskStyle.accent(colors)
        collapsedChevron.tintColor = AskStyle.quiet(colors)
        collapsedBar.accessibilityLabel = "Question: \(title)"
        // One line plus 12 pt above and below, never under the 44 pt target.
        let height = max(AskCard.quietControlMinimumHitSize, ceil(collapsedLabel.font.lineHeight) + 24)
        if collapsedBarHeight?.constant != height { collapsedBarHeight?.constant = height }
    }

    /// Moves VoiceOver to the control the toggle left on screen, which speaks
    /// the new state ("Collapsed" or "Expanded") as its value.
    func announceCollapseState() {
        let target: UIView = collapsedBar.isHidden ? collapseButton : collapsedBar
        UIAccessibility.post(notification: .layoutChanged, argument: target)
    }

    private func applyQuestion(_ question: AskQuestion, state: AskCardViewState) {
        let colors = state.colors
        captionLabel.font = AskStyle.caption
        captionLabel.textColor = AskStyle.quiet(colors)
        captionLabel.text = AskCard.caption(of: question, at: state.page, in: state.request)

        let display = AskCard.inlineQuestionDisplay(for: question.question, encoding: state.request.responseEncoding)
        let parts = AskCard.withContext(
            AskCard.inlineQuestionParts(
                for: display.summary.isEmpty ? "Review this request." : display.summary,
                title: question.title
            ),
            of: question
        )
        headlineRow.setHiddenIfChanged(parts.title == nil)
        if let title = parts.title {
            headlineLabel.attributedText = AskContextView.titleText(
                title, verbatim: parts.titleIsVerbatim, font: AskStyle.headline(.inline, for: title), color: AskStyle.text(colors)
            )
            headlineLabel.accessibilityLabel = "Question: \(title)"
        }
        contextView.setHiddenIfChanged(parts.body == nil)
        if let body = parts.body {
            contextView.apply(
                markdown: body,
                isAgents: state.request.responseEncoding == .ask,
                colors: colors,
                resourceAccess: state.resourceAccess
            )
        }
        if let command = display.commandPreview {
            commandPreview.apply(command: command, colors: colors)
        }
        commandPreview.setHiddenIfChanged(display.commandPreview == nil)
    }

    private func applyFooter(_ state: AskCardViewState) {
        let colors = state.colors
        statusLabel.font = AskStyle.caption
        statusLabel.text = state.failure ?? timeoutSummary(state.request)
        statusLabel.textColor = state.failure == nil ? AskStyle.quiet(colors) : AskStyle.trouble(colors)
        statusLabel.setHiddenIfChanged(statusLabel.text == nil)

        let isSeveral = state.request.questions.count > 1
        declineButton.configuration = AskStyle.button(.quiet, title: "Decline", colors)
        declineButton.accessibilityLabel = isSeveral ? "Decline all \(state.request.questions.count) questions" : "Decline"
        skipButton.configuration = AskStyle.button(.quiet, title: state.isLastPage ? "Skip & Send" : "Skip", colors)
        skipButton.setHiddenIfChanged(!isSeveral)
        loneSpacer.setHiddenIfChanged(isSeveral)
        for button in [declineButton, skipButton] { button.isEnabled = !state.isSubmitted }

        pagerDots.setHiddenIfChanged(pageButtons.isEmpty)
        for (index, button) in pageButtons.enumerated() {
            let current = index == state.page
            button.viewWithTag(1)?.backgroundColor = AskStyle.dot(isCurrent: current, colors)
            button.isEnabled = !state.isSubmitted
            button.accessibilityTraits = current ? [.button, .selected] : [.button]
        }
    }

    private func timeoutSummary(_ request: AskRequest) -> String? {
        guard let timeout = request.timeout, timeout > 0 else { return nil }
        let seconds = max(1, (timeout + 999) / 1000)
        return "Expires in about \(seconds) seconds"
    }

    // MARK: Height and scroll edges

    private func reportHeightIfNeeded() {
        let height = preferredHeight(for: bounds.width)
        guard height > 0, abs(height - lastReportedHeight) > 0.5 else { return }
        lastReportedHeight = height
        onHeightChange?()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateScrollEdges()
    }

    /// Hairlines mark the edges only while rows actually pass under them.
    private func updateScrollEdges() {
        let offset = scrollView.contentOffset.y
        let maxOffset = scrollView.contentSize.height - scrollView.bounds.height
        let scrollable = maxOffset > 0.5
        scrollView.isScrollEnabled = scrollable
        topEdge.alpha = scrollable && offset > 0.5 ? 1 : 0
        footerEdge.alpha = scrollable && offset < maxOffset - 0.5 ? 1 : 0
    }
}

// MARK: - Command preview

private final class AskCommandPreviewView: UIView {
    private let titleLabel = UILabel()
    private let commandLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.font = AskStyle.commandCaption
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.text = "Command"
        commandLabel.font = AskStyle.command
        commandLabel.adjustsFontForContentSizeCategory = true
        commandLabel.numberOfLines = 0
        commandLabel.lineBreakMode = .byCharWrapping
        let stack = UIStackView(arrangedSubviews: [titleLabel, commandLabel])
        stack.axis = .vertical
        stack.spacing = AskStyle.contextCaptionGap
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let insets = AskStyle.commandInsets
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.leading),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.trailing),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
        ])
        isAccessibilityElement = true
        accessibilityLabel = "Command preview"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(command: String, colors: ComposerThemeColors) {
        commandLabel.text = command
        commandLabel.textColor = AskStyle.text(colors)
        titleLabel.textColor = AskStyle.quiet(colors)
        AskStyle.frame(layer, colors)
        accessibilityValue = command
    }
}

// MARK: - Card controller

/// The inline Ask card in `ComposerBarController`'s Ask slot.
///
/// Owns the response rules: single-question single-choice sends on tap, other
/// single-choice taps advance after a short delay that any newer intent
/// cancels, Ignore omits the current answer, and the last page sends. A local
/// submission claim blocks a second response until delivery fails, and the
/// expanded sheet shares the page and draft answers both ways.
@MainActor
final class AskCardViewController: UIViewController {
    var onPageChange: ((Int) -> Void)?
    var onAnswersChange: (([String: AskAnswer]) -> Void)?
    /// The person folded or unfolded the card; the composer keeps the choice.
    var onCollapsedChange: ((Bool) -> Void)?
    var onSubmit: (([String: AskAnswer], @escaping AskResponseSubmission.Completion) -> Void)?
    var onIgnoreAll: ((@escaping AskResponseSubmission.Completion) -> Void)?
    /// The card's natural height changed (slot margins included).
    var onHeightChange: ((CGFloat) -> Void)?
    var autoAdvanceController: AskInlineAutoAdvanceController?
    var voiceInputManager: VoiceInputManager?

    private let card = AskCardView()
    private var request: AskRequest?
    private var currentPage = 0
    private var answers: [String: AskAnswer] = [:]
    private var submittedRequestID: String?
    private var failure: String?
    private var isCollapsed = false
    /// The last render showed a failed answer; a new failure opens a folded card.
    private var renderedFailure = false
    private var colors = ComposerThemeColors.placeholder
    private var reduceMotion = false
    private var resourceAccess = MarkdownResourceAccess.empty
    private var presentedAtNs: UInt64 = 0
    private var didRecordResponseMetric = false
    private let submission = AskResponseSubmission()
    private let ownedAutoAdvance = AskInlineAutoAdvanceController()
    private weak var expanded: AskCardExpandedViewController?
    private weak var optionDetail: AskOptionDetailViewController?

    private var pageAdvance: AskInlineAutoAdvanceController {
        autoAdvanceController ?? ownedAutoAdvance
    }

    override func loadView() {
        view = card
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        card.onOptionTap = { [weak self] option, question in self?.handleOptionTap(option, question: question) }
        card.onOptionDetail = { [weak self] option, question in self?.presentDetail(option, question: question) }
        card.onDecline = { [weak self] in
            AppHaptics.impact(style: .soft)
            self?.ignoreAll(surface: "inline")
        }
        card.onSkip = { [weak self] in self?.skipQuestion() }
        card.onExpand = { [weak self] in self?.presentExpanded() }
        card.onToggleCollapse = { [weak self] in self?.toggleCollapsed() }
        card.onSelectPage = { [weak self] page in self?.selectPage(page) }
        card.onHeightChange = { [weak self] in self?.reportHeight() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if presentedAtNs == 0 {
            presentedAtNs = AskCard.timestampNs()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if expanded == nil {
            pageAdvance.invalidate()
        }
    }

    /// Natural slot height at `width`.
    func preferredHeight(for width: CGFloat) -> CGFloat {
        card.preferredHeight(for: width)
    }

    func apply(
        request: AskRequest,
        currentPage: Int,
        answers: [String: AskAnswer],
        submittedRequestID: String?,
        failure: String?,
        isCollapsed: Bool,
        colors: ComposerThemeColors,
        reduceMotion: Bool,
        resourceAccess: MarkdownResourceAccess = .empty
    ) {
        let previous = self.request
        if previous?.id != request.id {
            didRecordResponseMetric = false
            presentedAtNs = AskCard.timestampNs()
        }
        submission.applyRequestIDChange(request.id)
        let clamped = AskCard.clampedPage(currentPage, for: request)
        let pageMoved = previous != nil && clamped != self.currentPage
        self.request = request
        self.currentPage = clamped
        self.answers = answers
        self.submittedRequestID = submittedRequestID
        self.failure = failure
        self.isCollapsed = isCollapsed
        self.colors = colors
        self.reduceMotion = reduceMotion
        self.resourceAccess = resourceAccess
        if previous != request {
            // A replaced request (or same-id content update) clamps the page
            // and cancels any pending advance.
            applyRequestIdentity(invalidatePending: true)
            if clamped != currentPage {
                onPageChange?(clamped)
            }
        } else {
            // The composer moves pages too (a typed answer advances); a page
            // change from anywhere cancels a pending advance.
            applyRequestIdentity(invalidatePending: pageMoved)
        }
        if isAskSubmitted {
            pageAdvance.invalidate()
        }
        render()
        expanded?.apply(
            request: request,
            currentPage: clamped,
            answers: answers,
            colors: colors,
            reduceMotion: reduceMotion,
            resourceAccess: resourceAccess
        )
        if let optionDetail, previous?.id != request.id {
            Router.finish(optionDetail)
        }
    }

    /// The Ask went away: close its expanded sheet or option detail and drop pending advances.
    func tearDown() {
        pageAdvance.invalidate()
        if let expanded {
            Router.finish(expanded)
        } else if let optionDetail {
            Router.finish(optionDetail)
        }
    }

    // MARK: Rules

    private var isAskSubmitted: Bool {
        guard let request else { return false }
        return submittedRequestID == request.id || submission.blocksResponse(to: request.id)
    }

    private var isSingleQuestionSingleSelect: Bool {
        guard let request else { return true }
        return request.questions.count == 1 && !request.questions[0].multiSelect
    }

    private var isLastQuestionPage: Bool {
        guard let request else { return false }
        return !isSingleQuestionSingleSelect && currentPage == request.questions.count - 1
    }

    private var currentQuestion: AskQuestion? {
        guard let request, currentPage < request.questions.count else { return nil }
        return request.questions[currentPage]
    }

    private func render() {
        guard let request else { return }
        let failure = failure ?? submission.failure(of: request.id)
        // The failure's words stand in the open card, so a failure
        // opens a folded card once; the person may fold it again.
        if failure != nil, !renderedFailure, isCollapsed {
            isCollapsed = false
            onCollapsedChange?(false)
        }
        renderedFailure = failure != nil
        card.apply(AskCardViewState(
            request: request,
            page: currentPage,
            answers: answers,
            isSubmitted: isAskSubmitted,
            failure: failure,
            colors: colors,
            reduceMotion: reduceMotion,
            isCollapsed: isCollapsed,
            resourceAccess: resourceAccess
        ))
    }

    /// Folds the open card to its bar, or opens it again. This is a view
    /// choice, not an answer: nothing is submitted, no selection or page is
    /// touched, and a pending auto-advance keeps its place. The composer owns
    /// the flag (`onCollapsedChange`), so it outlives this card's redraws.
    ///
    /// With Reduce Motion the swap is instant; otherwise the card cross-fades
    /// while the slot's height eases, and the transcript follows the composer.
    private func toggleCollapsed() {
        guard request != nil else { return }
        AppHaptics.impact(style: .light)
        let change = { [self] in
            isCollapsed.toggle()
            onCollapsedChange?(isCollapsed)
            render()
        }
        if reduceMotion {
            change()
            view.window?.layoutIfNeeded()
        } else {
            UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                UIView.transition(with: self.card, duration: 0.28, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                    change()
                }
                self.view.window?.layoutIfNeeded()
            }
        }
        card.announceCollapseState()
    }

    private func reportHeight() {
        let width = view.bounds.width
        guard width > 1 else { return }
        onHeightChange?(preferredHeight(for: width))
    }

    /// Opens an option's detail page, where the person may also choose it.
    private func presentDetail(_ option: AskOption, question: AskQuestion) {
        guard !isAskSubmitted, optionDetail == nil else { return }
        pageAdvance.invalidate()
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
            onChoose: { [weak self] option in self?.handleOptionTap(option, question: question, clears: false) }
        )
    }

    private func handleOptionTap(_ option: AskOption, question: AskQuestion, clears: Bool = true) {
        guard let request, !isAskSubmitted else { return }
        if let link = request.link, option.value == ExtensionUIRequest.confirmValue {
            // The person consented: open the page where the app cannot read it, then answer.
            AskLinkOpener.open(link, from: self)
        }
        var next = answers
        let outcome = AskCardShared.handleOptionTap(
            option, question: question, in: request, clears: clears, answers: &next
        )
        answers = next
        onAnswersChange?(next)
        pageAdvance.invalidate()
        if outcome == .answered {
            if request.questions.count == 1 {
                submitAnswers(next, surface: "inline")
            } else if !isLastQuestionPage {
                applyRequestIdentity(invalidatePending: false)
                pageAdvance.schedule(requestID: request.id, page: currentPage) { [weak self] in
                    self?.advanceToNextPage()
                }
            }
        }
        render()
    }

    /// Passes over one of several questions: an answer it had is left out.
    private func skipQuestion() {
        guard !isAskSubmitted, let question = currentQuestion else { return }
        AppHaptics.impact(style: .soft)
        pageAdvance.invalidate()
        // Skipped means omitted from the answer map.
        answers[question.id] = nil
        onAnswersChange?(answers)
        if isLastQuestionPage {
            submitAnswers(answers, surface: "inline")
        } else {
            advanceToNextPage()
        }
        render()
    }

    private func selectPage(_ page: Int) {
        pageAdvance.invalidate()
        guard page != currentPage else { return }
        setPage(page)
    }

    private func advanceToNextPage() {
        guard let request, currentPage < AskCard.pageCount(for: request) - 1 else { return }
        setPage(currentPage + 1)
    }

    private func setPage(_ page: Int) {
        guard let request else { return }
        currentPage = page
        onPageChange?(page)
        applyRequestIdentity(invalidatePending: true)
        render()
        UIAccessibility.post(
            notification: .announcement,
            argument: AskCard.pageAnnouncementText(
                page: page,
                questions: request.questions,
                isSingleQuestionSingleSelect: isSingleQuestionSingleSelect
            )
        )
    }

    private func applyRequestIdentity(invalidatePending: Bool) {
        guard let request else { return }
        pageAdvance.noteIdentity(request: request, page: currentPage)
        if invalidatePending {
            pageAdvance.invalidate()
        }
    }

    private func submitAnswers(_ submittedAnswers: [String: AskAnswer], surface: String) {
        guard let request, !isAskSubmitted else { return }
        pageAdvance.invalidate()
        submission.submit(requestID: request.id, deliver: { [weak self] complete in
            guard let self else { return }
            self.recordResponseMetric(
                result: submittedAnswers.isEmpty ? .empty : .answered,
                surface: surface,
                submittedAnswers: submittedAnswers
            )
            self.onSubmit?(submittedAnswers, complete)
            FeatureEducationTips.markPromptAnswered()
        }, completion: { [weak self] _ in
            self?.render()
        })
        render()
    }

    private func ignoreAll(surface: String) {
        guard let request, !isAskSubmitted else { return }
        pageAdvance.invalidate()
        submission.submit(requestID: request.id, deliver: { [weak self] complete in
            guard let self else { return }
            self.recordResponseMetric(result: .ignored, surface: surface, submittedAnswers: [:])
            self.onIgnoreAll?(complete)
            FeatureEducationTips.markPromptAnswered()
        }, completion: { [weak self] _ in
            self?.render()
        })
        render()
    }

    // MARK: Expanded sheet

    private func presentExpanded() {
        guard let request, expanded == nil else { return }
        pageAdvance.invalidate()
        AppHaptics.toolbarExpansion()
        let sheet = AskCardExpandedViewController()
        sheet.voiceInputManager = voiceInputManager
        sheet.apply(
            request: request,
            currentPage: currentPage,
            answers: answers,
            colors: colors,
            reduceMotion: reduceMotion,
            resourceAccess: resourceAccess
        )
        sheet.onPageChange = { [weak self] page in
            guard let self, page != self.currentPage else { return }
            self.currentPage = page
            self.onPageChange?(page)
            self.applyRequestIdentity(invalidatePending: true)
            self.render()
        }
        sheet.onAnswersChange = { [weak self] answers in
            self?.answers = answers
            self?.onAnswersChange?(answers)
            self?.render()
        }
        sheet.onSubmit = { [weak self] answers in
            self?.answers = answers
            self?.submitAnswers(answers, surface: "expanded")
        }
        sheet.onIgnoreAll = { [weak self] in
            self?.ignoreAll(surface: "expanded")
        }
        expanded = sheet
        Router.present(
            sheet,
            presentation: ModalPresentation.sheet.detents(
                [.medium(), .large()],
                grabber: true,
                selected: .large,
                cornerRadius: 28
            ),
            from: self,
            onDismiss: { [weak self] in
                self?.expanded = nil
            }
        )
    }

    private func recordResponseMetric(
        result: AppAskResponse.Result,
        surface: String,
        submittedAnswers: [String: AskAnswer]
    ) {
        guard !didRecordResponseMetric, let request else { return }
        didRecordResponseMetric = true
        let startedNs = presentedAtNs == 0 ? AskCard.timestampNs() : presentedAtNs
        Telemetry.record(
            AskCard.responseEvent(
                request: request,
                answers: submittedAnswers,
                result: result,
                surface: surface,
                durationMs: Double((AskCard.timestampNs() &- startedNs) / 1_000_000)
            ),
            sessionId: request.sessionId,
            workspaceId: request.workspaceId
        )
    }
}
