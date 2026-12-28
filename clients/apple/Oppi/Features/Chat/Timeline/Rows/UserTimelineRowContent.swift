import UIKit

/// Native UIKit user row — handles text, upload badges, repo-pointer badges, and image messages.
struct UserTimelineRowConfiguration: UIContentConfiguration {
    var text: String
    let images: [ImageAttachment]
    var fetchWorkspaceFileData: ((_ path: String) async throws -> Data)? = nil
    /// Stored session attachment bytes, for a committed message's images. The second
    /// argument is the session the reference names, when it names one.
    var fetchSessionAttachment: ((_ attachmentId: String, _ sessionId: String?) async throws -> Data)? = nil
    var onOpenPathPill: ((UserMessagePathPill, UIView, PaneOpenPlacement) -> Void)? = nil
    /// Places from panes and things the message carried, drawn in full as cards under the text.
    var context: [PromptContextItem] = []
    /// Opens a card's place (`PromptContextItem.opensPlace`) in a pane.
    var onOpenContextItem: ((PromptContextItem, UIView) -> Void)? = nil
    let canFork: Bool
    let onFork: (() -> Void)?
    var itemID: String? = nil
    var interactionContext: TimelineInteractionContext? = nil
    var increasedContrast: Bool = false
    var differentiateWithoutColor: Bool = false
    var chromeStyle: ChatTimelineChromeStyle = .standard
    /// Loads the Genmoji an Agent icon names, so an agent message card draws its
    /// sender's icon exactly as an assistant row draws its own.
    var iconAssetCache: IconAssetCache? = nil
    /// Set for an agent message: another session sent this input. The row drops the
    /// user card fill and prompt glyph, names the sender in a card header, and folds
    /// a long message behind a preview.
    var agentMessage: AgentMessageCard? = nil
    /// Set for an answered ask in the chat style: the bubble folds to each question
    /// and its answer, and opens to `text`, the full option list.
    var askRecap: AskAnswerRecap? = nil
    /// The chat the message is in: a path in its code spans opens from there.
    var origin = MarkdownResourceAccess.Identity()

    func makeContentView() -> any UIView & UIContentView {
        UserTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }

    /// As it may be shown now: no thing behind its lock is named.
    @MainActor
    fileprivate func withLocks() -> Self {
        var shown = self
        shown.text = ThingMentions.shown(text, with: context)
        return shown
    }
}

/// Layout facts for the user bubble stack.
struct UserTimelineBubbleContent {
    let displayText: String
    let displayWasTruncated: Bool
    let visibleBadges: [UserMessageAttachmentBadge]
    let nonImagePathPills: [UserMessagePathPill]
    let inlineImagePathPills: [UserMessagePathPill]

    var showsTextRow: Bool { !displayText.isEmpty }

    @MainActor
    static func resolve(text: String, images: [ImageAttachment]) -> Self {
        let parsed = UserMessageAttachmentPresentation.parse(rawText: text)
        let display = UserTimelineRowContentView.displayText(for: parsed.visibleText)
        let inlineImagePathPills = parsed.pathPills.filter { pill in
            guard pill.supportsInlinePreview else { return false }
            // Uploaded image attachments can arrive in two forms for the same
            // user message: optimistic local image data plus the uploaded
            // workspace path pill. When both are present, prefer the real image
            // attachment and suppress the redundant inline file preview.
            if !images.isEmpty, pill.kind == .uploadedFile {
                return false
            }
            return true
        }
        let nonImagePathPills = parsed.pathPills.filter { !$0.supportsInlinePreview }
        let visibleBadges = UserTimelineRowContentView.filteredAttachmentBadges(
            parsed.badges,
            images: images,
            inlineImagePathPills: inlineImagePathPills,
            pathPills: parsed.pathPills
        )
        return Self(
            displayText: display.text,
            displayWasTruncated: display.wasTruncated,
            visibleBadges: visibleBadges,
            nonImagePathPills: nonImagePathPills,
            inlineImagePathPills: inlineImagePathPills
        )
    }
}

/// Icon and prefix color for path pills on the user card. Every kind uses
/// `userMessageText` so 11 pt prefixes meet 4.5:1 and 12 pt icons meet 3:1
/// on default and Increase Contrast fills. Kinds differ by symbol and label.
enum UserTimelinePathPillChrome {
    static func glyphAndTextColor(
        for kind: UserMessagePathPill.Kind,
        palette: ThemePalette
    ) -> UIColor {
        switch kind {
        case .uploadedFile, .reviewFile, .repoFile, .gitCommit:
            return palette.ui.userMessageText
        }
    }
}

/// Long press and double-tap on the message belong to native text selection;
/// the row adds no copy gesture or menu of its own, but for a plugin's message
/// (`messageMenu`).
final class UserTimelineRowContentView: UIView, UIContentView {
    /// UIControl so the outer timeline can cancel the touch and take a vertical
    /// drag. A tap recognizer on the first-row commit chip ate pull-to-top.
    private final class PathPillControl: UIControl {
        override var isHighlighted: Bool {
            didSet { alpha = isHighlighted ? 0.72 : 1 }
        }
    }

    /// The agent card's header. It is the accessible fold control (a button whose
    /// value is Expanded/Collapsed) and carries the sender's session as a custom
    /// action; touches belong to the cell, which folds on selection, so the control
    /// never takes a tap of its own.
    private final class AgentCardHeaderControl: UIControl {
        var onActivate: (() -> Void)?

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            false
        }

        override func accessibilityActivate() -> Bool {
            guard let onActivate else { return false }
            onActivate()
            return true
        }
    }

    private let outerStack = UIStackView()
    private let bubbleContainer = TimelineChromeSurfaceView()
    private let accentBar = UIView()
    private let youCaption = UILabel()
    private let agentHeader = UIView()
    private let agentHeaderToggle = AgentCardHeaderControl()
    private let agentHeaderStack = UIStackView()
    /// The sender's identity: its saved Agent's emoji, symbol, or Genmoji, or the
    /// global avatar. The same view the chat title and the empty chat draw it with.
    private let agentIconView = IconChoiceUIView(frameSize: UserTimelineRowContentView.agentCardIconSize)
    /// Keeps the mark level with the sender's name instead of centred on the
    /// header's two text lines; it takes the title stack's height, so the header
    /// is no taller than its text.
    private let agentIconSlot = UIView()
    /// Whether the header drew a sender's identity, so a row reused for something
    /// else puts the global avatar back instead of keeping the last sender's Genmoji.
    private var agentIconShowsSender = false
    /// Copies a plugin's whole message or opens it in the reader, folded or open, from
    /// wherever a long press does not select its text.
    private let messageMenuHandler = TimelineRowContextMenuHandler()
    private lazy var messageMenu = UIContextMenuInteraction(delegate: messageMenuHandler)
    private let agentTitleStack = UIStackView()
    private let agentSenderButton = UIButton(type: .custom)
    private let agentIntentLabel = UILabel()
    private let agentChevronView = UIImageView()
    private let agentPreviewLabel = UILabel()
    private let bubbleStack = UIStackView()
    private var bubbleStackEdges: TimelineEdgeConstraints?
    /// Conversation chrome only: the trailing bubble's width, resolved from
    /// the row width at layout (`updateConversationBubbleWidth`).
    private var conversationBubbleWidthConstraint: NSLayoutConstraint?
    /// Conversation chrome only: an agent card that can fold spans the row in
    /// both states, so folding never changes its width.
    private var agentCardFullWidthConstraint: NSLayoutConstraint?
    /// Conversation chrome only: the image strip hugs its thumbnails up to the
    /// row width so `outerStack.alignment = .trailing` keeps them flush with the
    /// bubble, while overflowing strips cap at row width and scroll horizontally.
    private var conversationImageStripMaxWidthConstraint: NSLayoutConstraint?
    /// Unwrapped width of the bubble's content, or nil when the bubble holds
    /// a table, extra markdown blocks, context cards, or an ask recap and takes
    /// the full bubble width.
    private var conversationNaturalContentWidth: CGFloat?
    private let attachmentBadgeRow = UIStackView()
    private let attachmentBadgeSpacer = UIView()
    private let pathPillRow = UIStackView()
    private let contextCardStack = UIStackView()
    private let askRecapView = AskAnswerRecapView()
    /// What the context cards were last built from: UIKit re-applies an unchanged
    /// configuration during layout, and rebuilding highlighted code each time costs.
    private var renderedContextCards: ContextCardInputs?
    private let textRow = UIStackView()
    private let iconLabel = UILabel()
    private let bodyStack = UIStackView()
    private let messageTextView = VerticalPanPassthroughTextView()
    private(set) lazy var textLinkDelegate = TimelineTextLinkDelegate(
        classifyLink: { [weak self] url in
            self?.pathRequest(for: url) ?? MarkdownLinkInteractionSupport.classify(url, workspaceID: nil)
        },
        requestForTap: { [weak self] url in
            self?.pathRequest(for: url) ?? MarkdownLinkInteractionSupport.contextFreeRequest(for: url)
        },
        editMenu: { [weak self] textView, range, suggestedActions in
            guard let self else { return nil }
            return ReviewCommentSelectionEditMenuSupport.buildMenu(
                textView: textView,
                range: range,
                suggestedActions: suggestedActions,
                router: self.currentConfiguration.interactionContext?.reviewCommentSelectionContext?.dispatcher,
                sourceContext: self.currentConfiguration.interactionContext?.sourceContext(
                    surface: .userMessage,
                    sourceLabel: PromptContextItem.chatMessageTitle(self.currentConfiguration.text),
                    timelineItemId: self.currentConfiguration.itemID
                )
            )
        }
    )
    private var extraMarkdownTextViews: [VerticalPanPassthroughTextView] = []
    private var tableBlockViews: [NativeTableBlockView] = []
    private let imageStrip = UserTimelineImageStripView()

    /// The sender's identity mark beside its name in the card header.
    static let agentCardIconSize: CGFloat = 18
    private static let maxDisplayCharacters = 12_000
    private static let maxDisplayLines = 220
    private static let truncatedDisplaySuffix = "\n\n… message truncated for display. Use Copy for full content."
    private static let slowApplyThresholdMs = 120

    private var currentConfiguration: UserTimelineRowConfiguration
    private var hasAppliedConfiguration = false
    private var previousThemeID: ThemeID?
    /// What the markdown body was last rendered from. UIKit re-applies an unchanged
    /// configuration during layout passes; rebuilding the body each time recreated every
    /// table cell's text view and fed the cell's sizing again, so one long agent report
    /// with a wrapped table held the main thread for seconds while it scrolled on screen.
    private var renderedMarkdownBody: MarkdownBodyInputs?

    private struct MarkdownBodyInputs: Equatable {
        /// A recycled row for another item rebuilds even with identical text, so a live
        /// selection never carries over to the wrong message.
        let itemID: String?
        let text: String
        let themeID: ThemeID
        let textColor: UIColor
        let typographyRevision: UInt64
        let origin: MarkdownResourceAccess.Identity
    }

    /// What a path in the message opens as, from the message's own chat.
    private func pathRequest(for url: URL) -> AppOpenRequest? {
        guard ResourceReferenceURL.isReference(url) else { return nil }
        let origin = currentConfiguration.origin
        return MarkdownLinkInteractionSupport.classify(
            url, serverID: origin.serverID, workspaceID: origin.workspaceID, sessionID: origin.sessionID
        )
    }

    private var isReviewCommentSelectionEnabled: Bool {
        currentConfiguration.interactionContext?.reviewCommentSelectionContext != nil
    }

    private var isConversationUser: Bool {
        currentConfiguration.chromeStyle == .conversation && currentConfiguration.agentMessage == nil
    }

    /// `currentConfiguration` is what it shows of this.
    private var given: UserTimelineRowConfiguration

    init(configuration: UserTimelineRowConfiguration) {
        given = configuration
        currentConfiguration = configuration.withLocks()
        super.init(frame: .zero)
        setupViews()
        apply(configuration: currentConfiguration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var configuration: UIContentConfiguration {
        get { given }
        set {
            guard let config = newValue as? UserTimelineRowConfiguration else { return }
            given = config
            apply(configuration: config.withLocks())
            setNeedsUpdateProperties()
        }
    }

    /// Follows the locks of the things the message names, as their cards do.
    override func updateProperties() {
        super.updateProperties()
        guard given.context.contains(where: { $0.thing != nil }) else { return }
        let next = given.withLocks()
        guard next.text != currentConfiguration.text else { return }
        apply(configuration: next)
        ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    // MARK: - Setup

    private func setupViews() {
        backgroundColor = .clear

        outerStack.translatesAutoresizingMaskIntoConstraints = false
        outerStack.axis = .vertical
        outerStack.alignment = .fill
        outerStack.spacing = 6
        outerStack.isLayoutMarginsRelativeArrangement = true
        // The timeline scrolls under the navigation bar and composer. Safe-area
        // margins would grow this row while it passes under them, stretching
        // the card as it leaves or enters the screen.
        outerStack.insetsLayoutMarginsFromSafeArea = false
        outerStack.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: TimelineSpeakerChrome.userTurnSpacingAbove,
            leading: 0,
            bottom: 0,
            trailing: 0
        )

        imageStrip.onOpenPathPill = { [weak self] pill in self?.openPathPill(pill) }

        // Bubble container — elevated user card; the fill marks it.
        bubbleContainer.translatesAutoresizingMaskIntoConstraints = false
        bubbleContainer.clipsToBounds = true

        // Leading strip, shown only when a custom theme sets userMessageAccent.
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.isUserInteractionEnabled = false
        accentBar.isAccessibilityElement = false
        accentBar.accessibilityIdentifier = "chat.user.accent"

        youCaption.translatesAutoresizingMaskIntoConstraints = false
        youCaption.text = String(localized: "You")
        youCaption.font = AppFont.systemSmall
        youCaption.adjustsFontForContentSizeCategory = true
        youCaption.isAccessibilityElement = false
        youCaption.accessibilityIdentifier = "chat.user.you-caption"

        bubbleStack.translatesAutoresizingMaskIntoConstraints = false
        bubbleStack.axis = .vertical
        bubbleStack.alignment = .fill
        bubbleStack.spacing = TimelineSpeakerChrome.userBubbleContentSpacing

        attachmentBadgeRow.translatesAutoresizingMaskIntoConstraints = false
        attachmentBadgeRow.axis = .horizontal
        attachmentBadgeRow.alignment = .leading
        attachmentBadgeRow.spacing = 6

        attachmentBadgeSpacer.setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        attachmentBadgeSpacer.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)

        pathPillRow.translatesAutoresizingMaskIntoConstraints = false
        pathPillRow.axis = .vertical
        pathPillRow.alignment = .leading
        pathPillRow.spacing = 6

        contextCardStack.translatesAutoresizingMaskIntoConstraints = false
        contextCardStack.axis = .vertical
        contextCardStack.alignment = .fill
        contextCardStack.spacing = 8

        // Agent message header: sender identity, sender name, intent, fold chevron.
        // The fold control is the header's accessible element; the sender name is a
        // touch target inside it, offered to assistive tech as a custom action.
        agentHeader.translatesAutoresizingMaskIntoConstraints = false
        agentHeaderToggle.translatesAutoresizingMaskIntoConstraints = false
        agentHeaderStack.translatesAutoresizingMaskIntoConstraints = false
        agentHeaderStack.axis = .horizontal
        agentHeaderStack.alignment = .center
        agentHeaderStack.spacing = 10
        agentHeaderStack.isUserInteractionEnabled = true

        agentIconSlot.translatesAutoresizingMaskIntoConstraints = false
        agentIconView.translatesAutoresizingMaskIntoConstraints = false
        // Decorative inside the header: the header's label already names the sender.
        agentIconSlot.isUserInteractionEnabled = false

        agentTitleStack.axis = .vertical
        agentTitleStack.alignment = .fill
        agentTitleStack.spacing = 2

        agentSenderButton.translatesAutoresizingMaskIntoConstraints = false
        agentSenderButton.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
        agentSenderButton.titleLabel?.adjustsFontForContentSizeCategory = true
        agentSenderButton.titleLabel?.lineBreakMode = .byTruncatingTail
        agentSenderButton.titleLabel?.numberOfLines = 2
        agentSenderButton.contentHorizontalAlignment = .leading
        // A touch target inside the header element, not a second element: the
        // header offers the same action as a custom action.
        agentSenderButton.isAccessibilityElement = false
        agentSenderButton.addAction(
            UIAction { [weak self] _ in self?.currentConfiguration.agentMessage?.onOpenSender?() },
            for: .touchUpInside
        )

        agentIntentLabel.translatesAutoresizingMaskIntoConstraints = false
        agentIntentLabel.font = .preferredFont(forTextStyle: .caption1)
        agentIntentLabel.adjustsFontForContentSizeCategory = true
        agentIntentLabel.numberOfLines = 1
        agentIntentLabel.lineBreakMode = .byTruncatingTail
        agentIntentLabel.isAccessibilityElement = false

        agentChevronView.translatesAutoresizingMaskIntoConstraints = false
        agentChevronView.contentMode = .scaleAspectFit
        agentChevronView.setContentCompressionResistancePriority(.required, for: .horizontal)
        agentChevronView.isAccessibilityElement = false
        agentChevronView.isHidden = true

        agentPreviewLabel.translatesAutoresizingMaskIntoConstraints = false
        agentPreviewLabel.font = AppFont.messageBody
        agentPreviewLabel.adjustsFontForContentSizeCategory = true
        agentPreviewLabel.numberOfLines = AgentMessageCard.collapsedLineLimit
        agentPreviewLabel.lineBreakMode = .byTruncatingTail
        agentPreviewLabel.isHidden = true
        agentHeader.isHidden = true

        agentTitleStack.addArrangedSubview(agentSenderButton)
        agentTitleStack.addArrangedSubview(agentIntentLabel)
        agentIconSlot.addSubview(agentIconView)
        agentHeaderStack.addArrangedSubview(agentIconSlot)
        agentHeaderStack.addArrangedSubview(agentTitleStack)
        agentHeaderStack.addArrangedSubview(UIView())
        agentHeaderStack.addArrangedSubview(agentChevronView)
        agentHeader.addSubview(agentHeaderToggle)
        agentHeader.addSubview(agentHeaderStack)

        // Text row (❯ + message).
        textRow.translatesAutoresizingMaskIntoConstraints = false
        textRow.axis = .horizontal
        textRow.alignment = .top
        textRow.spacing = 6

        iconLabel.translatesAutoresizingMaskIntoConstraints = false
        iconLabel.text = "❯"
        iconLabel.font = AppFont.monoLargeSemibold
        iconLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        iconLabel.setContentHuggingPriority(.required, for: .horizontal)

        configureMarkdownTextView(messageTextView)

        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        bodyStack.axis = .vertical
        bodyStack.alignment = .fill
        bodyStack.spacing = 8
        bodyStack.addArrangedSubview(messageTextView)

        textRow.addArrangedSubview(iconLabel)
        textRow.addArrangedSubview(bodyStack)

        bubbleStack.addArrangedSubview(agentHeader)
        bubbleStack.addArrangedSubview(youCaption)
        bubbleStack.addArrangedSubview(attachmentBadgeRow)
        bubbleStack.addArrangedSubview(pathPillRow)
        bubbleStack.addArrangedSubview(agentPreviewLabel)
        bubbleStack.addArrangedSubview(textRow)
        bubbleStack.addArrangedSubview(contextCardStack)
        askRecapView.isHidden = true
        bubbleStack.addArrangedSubview(askRecapView)
        bubbleContainer.addSubview(bubbleStack)
        bubbleContainer.addSubview(accentBar)
        // Constants come from the chrome style in applyChromeGeometry.
        let edges = TimelineEdgeConstraints(pinning: bubbleStack, to: bubbleContainer)
        bubbleStackEdges = edges
        conversationBubbleWidthConstraint = bubbleContainer.widthAnchor.constraint(equalToConstant: 0)
        agentCardFullWidthConstraint = bubbleContainer.widthAnchor.constraint(equalTo: outerStack.widthAnchor)
        conversationImageStripMaxWidthConstraint = imageStrip.widthAnchor.constraint(
            lessThanOrEqualTo: outerStack.widthAnchor
        )
        NSLayoutConstraint.activate(edges.all + [
            accentBar.leadingAnchor.constraint(equalTo: bubbleContainer.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: bubbleContainer.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: bubbleContainer.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: TimelineSpeakerChrome.accentBarWidth),

            agentHeaderToggle.leadingAnchor.constraint(equalTo: agentHeader.leadingAnchor),
            agentHeaderToggle.trailingAnchor.constraint(equalTo: agentHeader.trailingAnchor),
            agentHeaderToggle.topAnchor.constraint(equalTo: agentHeader.topAnchor),
            agentHeaderToggle.bottomAnchor.constraint(equalTo: agentHeader.bottomAnchor),

            agentHeaderStack.leadingAnchor.constraint(equalTo: agentHeader.leadingAnchor),
            agentHeaderStack.trailingAnchor.constraint(equalTo: agentHeader.trailingAnchor),
            agentHeaderStack.topAnchor.constraint(equalTo: agentHeader.topAnchor),
            agentHeaderStack.bottomAnchor.constraint(equalTo: agentHeader.bottomAnchor),

            agentIconSlot.widthAnchor.constraint(equalToConstant: Self.agentCardIconSize),
            agentIconSlot.heightAnchor.constraint(equalTo: agentTitleStack.heightAnchor),
            // Level with the sender name, not the slot's top: the name is what the icon labels.
            agentIconView.centerYAnchor.constraint(equalTo: agentSenderButton.centerYAnchor),
            agentIconView.centerXAnchor.constraint(equalTo: agentIconSlot.centerXAnchor),
            agentChevronView.widthAnchor.constraint(equalToConstant: 14),
            agentChevronView.heightAnchor.constraint(equalToConstant: 14),
        ])

        outerStack.addArrangedSubview(imageStrip)
        outerStack.addArrangedSubview(bubbleContainer)

        addSubview(outerStack)

        // An image-only row has nothing that can stretch (the strip and its
        // thumbnails have a fixed height), so in a frame taller than the row the
        // bottom pin gives way and the row sits at the top instead of breaking
        // the thumbnails' size. Self-sizing still fits the row to the stack.
        let bottomPin = outerStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomPin.priority = .required - 1
        NSLayoutConstraint.activate([
            outerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            outerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            outerStack.topAnchor.constraint(equalTo: topAnchor),
            outerStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            bottomPin,
        ])
    }

    // MARK: - Apply

    private func apply(configuration: UserTimelineRowConfiguration) {
        let applyStartNs = ChatTimelinePerf.timestampNs()
        let previousConfiguration = currentConfiguration
        currentConfiguration = configuration
        accessibilityIdentifier = configuration.itemID.map {
            configuration.agentMessage == nil
                ? "chat.timeline.user.\($0)"
                : "chat.agent-message.\($0)"
        }
        let palette = ThemeRuntimeState.currentPalette()
        iconLabel.textColor = bodyTextColor(palette)
        applySpeakerChrome(palette: palette)

        let content = UserTimelineBubbleContent.resolve(
            text: configuration.text,
            images: configuration.images
        )
        // A folded message draws only its preview, so the Markdown body (tables and
        // all) is not built until the reader opens it.
        let isFoldedAgentMessage = configuration.agentMessage.map { !$0.showsWholeMessage } ?? false
        let isFoldedAskRecap = configuration.askRecap.map { !$0.isExpanded } ?? false
        if isFoldedAgentMessage || isFoldedAskRecap {
            clearMarkdownBody()
        } else {
            applyMarkdownBody(content.displayText, palette: palette)
        }
        updateAttachmentBadges(content.visibleBadges, palette: palette)
        updatePathPills(content.nonImagePathPills, palette: palette)
        updateContextCards(configuration.context, palette: palette)
        applyAgentCard(palette: palette)
        applyAskRecap(palette: palette)
        textRow.isHidden = !content.showsTextRow || isFoldedAgentMessage || isFoldedAskRecap
        // The card shows only around something it draws. Images sit in the strip
        // above it, so a message that is only images is just the strip, with no
        // empty card under it. The You caption alone still makes a card.
        bubbleContainer.isHidden = bubbleStack.arrangedSubviews.allSatisfy(\.isHidden)
        iconLabel.isHidden = !content.showsTextRow
            || configuration.chromeStyle == .conversation
            || configuration.agentMessage != nil
        applyChromeGeometry()

        updateReviewCommentSelectionPolicy()

        let currentThemeID = ThemeRuntimeState.currentThemeID()
        let imagesChanged = previousConfiguration.images != configuration.images
        let previousContent = UserTimelineBubbleContent.resolve(
            text: previousConfiguration.text,
            images: previousConfiguration.images
        )
        let inlineImagePillsChanged = previousContent.inlineImagePathPills != content.inlineImagePathPills
        let fetchChanged = previousConfiguration.fetchWorkspaceFileData == nil && configuration.fetchWorkspaceFileData != nil
        let attachmentFetchChanged = previousConfiguration.fetchSessionAttachment == nil
            && configuration.fetchSessionAttachment != nil
        let paletteChanged = previousThemeID != currentThemeID
        let chromeStyleChanged = previousConfiguration.chromeStyle != configuration.chromeStyle
            || (previousConfiguration.agentMessage != nil) != (configuration.agentMessage != nil)
        let shouldRefreshImages = !hasAppliedConfiguration || imagesChanged || inlineImagePillsChanged
            || fetchChanged || attachmentFetchChanged || paletteChanged || chromeStyleChanged
        if shouldRefreshImages {
            imageStrip.update(
                images: configuration.images,
                inlineImagePathPills: content.inlineImagePathPills,
                palette: palette,
                fetchWorkspaceFileData: configuration.fetchWorkspaceFileData,
                fetchSessionAttachment: configuration.fetchSessionAttachment
            )
            if imageStrip.needsScrollToTrailingEdge { setNeedsLayout() }
        }

        previousThemeID = currentThemeID
        hasAppliedConfiguration = true

        let durationMs = ChatTimelinePerf.elapsedMs(since: applyStartNs)
        if durationMs >= Self.slowApplyThresholdMs {
            ClientLog.info(
                "ChatPerf",
                "Slow user row apply",
                metadata: [
                    "durationMs": String(durationMs),
                    "textChars": String(configuration.text.count),
                    "displayChars": String(content.displayText.count),
                    "displayTruncated": content.displayWasTruncated ? "true" : "false",
                    "imageCount": String(configuration.images.count),
                    "imageBase64Chars": String(Self.totalBase64CharacterCount(for: configuration.images)),
                    "imagesChanged": imagesChanged ? "true" : "false",
                    "paletteChanged": paletteChanged ? "true" : "false",
                ]
            )
        }
    }

    /// An answered ask in the chat style: its pairs while folded, and the footer
    /// that opens or closes the full list in both states.
    private func applyAskRecap(palette: ThemePalette) {
        guard let recap = currentConfiguration.askRecap else {
            askRecapView.isHidden = true
            return
        }
        askRecapView.isHidden = false
        askRecapView.apply(
            recap,
            textColor: bodyTextColor(palette),
            identifierScope: currentConfiguration.itemID.map { "chat.timeline.user.\($0)" }
        )
    }

    /// User text sits on the user fill; an agent message has no fill, so it uses body text.
    private func bodyTextColor(_ palette: ThemePalette) -> UIColor {
        currentConfiguration.agentMessage == nil ? palette.userMessageText : palette.fg
    }

    /// The agent message card's header, its folded preview, and the fold state.
    /// A plain user message hides all of it, including the accessibility identity
    /// of a row this cell drew before reuse.
    private func applyAgentCard(palette: ThemePalette) {
        guard let card = currentConfiguration.agentMessage else {
            resetAgentCard(palette: palette)
            return
        }
        let senderName = card.origin.senderName
        let isFolded = !card.showsWholeMessage
        let canFold = card.canExpand && card.onToggleExpand != nil
        let scope = currentConfiguration.itemID.map { "chat.agent-message.\($0)" }

        agentHeader.isHidden = false
        applySenderIdentity(card, palette: palette)
        let selectsText = !isFolded && isReviewCommentSelectionEnabled
        hostMessageMenu(on: card.origin.source == nil ? nil : selectsText ? agentHeader : bubbleContainer)

        agentSenderButton.setTitle(senderName, for: .normal)
        // The name is the one tappable thing in the header: it reads in the
        // caption's accent while it opens a session, and as plain text otherwise.
        let nameColor = card.onOpenSender == nil ? palette.ui.fg : palette.ui.purple
        agentSenderButton.setTitleColor(nameColor, for: .normal)
        agentSenderButton.setTitleColor(nameColor.withAlphaComponent(0.6), for: .highlighted)
        agentSenderButton.setTitleColor(palette.ui.fg, for: .disabled)
        agentSenderButton.isEnabled = card.onOpenSender != nil
        agentSenderButton.accessibilityIdentifier = scope.map { "\($0).open-sender" }

        agentIntentLabel.text = card.origin.intentSubtitle
        agentIntentLabel.textColor = palette.ui.fgDim

        agentChevronView.isHidden = !card.canExpand
        agentChevronView.tintColor = palette.ui.comment
        agentChevronView.image = card.canExpand
            ? UIImage.scaledSymbol(
                card.isExpanded ? "chevron.up" : "chevron.down",
                style: .caption1,
                weight: .semibold
            )
            : nil

        agentPreviewLabel.isHidden = !isFolded
        agentPreviewLabel.text = isFolded ? card.preview : nil
        agentPreviewLabel.textColor = bodyTextColor(palette)
        agentPreviewLabel.isAccessibilityElement = isFolded
        agentPreviewLabel.accessibilityLabel = isFolded ? card.preview : nil
        agentPreviewLabel.accessibilityIdentifier = isFolded
            ? scope.map { "\($0).preview" }
            : nil

        agentHeaderToggle.isAccessibilityElement = true
        agentHeaderToggle.accessibilityIdentifier = scope.map { "\($0).header" }
        agentHeaderToggle.accessibilityLabel = card.origin.spokenCaption
        agentHeaderToggle.accessibilityValue = canFold
            ? (card.isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
            : nil
        // A header with nothing to fold does not advertise one.
        agentHeaderToggle.accessibilityTraits = canFold ? .button : .staticText
        agentHeaderToggle.onActivate = canFold ? card.onToggleExpand : nil
        agentHeaderToggle.accessibilityCustomActions = card.onOpenSender == nil ? nil : [
            UIAccessibilityCustomAction(
                name: String(localized: "Open \(senderName)"),
                target: self,
                selector: #selector(openAgentSender)
            )
        ]
    }

    /// The header's identity slot. A sender the store knows draws its saved Agent's
    /// icon; an unknown sender, or one launched without an Agent, draws the same
    /// global avatar an assistant row shows for that session. Precedence is
    /// `AssistantIdentityPresentation`'s, not a rule invented here.
    private func applySenderIdentity(_ card: AgentMessageCard, palette: ThemePalette) {
        switch card.senderIdentity {
        case .globalAvatar:
            agentIconView.apply(.piAvatar)
        case .agent:
            agentIconView.apply(
                .choice(card.senderIcon, purpose: .agent, sandbox: false),
                assetCache: currentConfiguration.iconAssetCache
            )
        }
        agentIconShowsSender = true
    }

    /// The header's custom action: the same owner action as tapping the name.
    @objc private func openAgentSender() -> Bool {
        guard let open = currentConfiguration.agentMessage?.onOpenSender else { return false }
        open()
        return true
    }

    private func hostMessageMenu(on host: UIView?) {
        guard messageMenu.view !== host else { return }
        messageMenu.view?.removeInteraction(messageMenu)
        messageMenuHandler.provider = self
        host?.addInteraction(messageMenu)
    }

    private func resetAgentCard(palette: ThemePalette) {
        agentHeader.isHidden = true
        hostMessageMenu(on: nil)
        if agentIconShowsSender {
            // Reuse must not carry this sender's Agent icon, or leave its Genmoji
            // request running, under whatever this row draws next.
            agentIconShowsSender = false
            agentIconView.apply(.piAvatar)
        }
        agentChevronView.image = nil
        agentChevronView.isHidden = true
        agentPreviewLabel.isHidden = true
        agentPreviewLabel.text = nil
        agentPreviewLabel.isAccessibilityElement = false
        agentPreviewLabel.accessibilityLabel = nil
        agentPreviewLabel.accessibilityIdentifier = nil

        agentHeaderToggle.accessibilityIdentifier = nil
        agentHeaderToggle.accessibilityLabel = nil
        agentHeaderToggle.accessibilityValue = nil
        agentHeaderToggle.accessibilityTraits = []
        agentHeaderToggle.accessibilityCustomActions = nil
        agentHeaderToggle.onActivate = nil

        agentSenderButton.accessibilityIdentifier = nil
    }

    private func applySpeakerChrome(palette: ThemePalette) {
        if currentConfiguration.agentMessage != nil {
            // Not the user's card: outlined, unfilled, with the sender in its header.
            bubbleContainer.backgroundColor = TimelineSpeakerChrome.assistantFill(from: palette)
            bubbleContainer.layer.borderWidth = currentConfiguration.increasedContrast
                ? TimelineSpeakerChrome.increasedContrastBorderWidth
                : 1
            bubbleContainer.layer.borderColor = palette.ui.comment
                .withAlphaComponent(currentConfiguration.increasedContrast ? 1 : 0.5).cgColor
            accentBar.isHidden = true
            // The header names the sender, so the caption and the prompt glyph go.
            youCaption.isHidden = true
            youCaption.isAccessibilityElement = false
            youCaption.accessibilityLabel = nil
            outerStack.directionalLayoutMargins = NSDirectionalEdgeInsets(
                top: TimelineSpeakerChrome.userTurnSpacingAbove,
                leading: 0,
                bottom: 0,
                trailing: 0
            )
            return
        }
        bubbleContainer.backgroundColor = TimelineSpeakerChrome.userFill(
            from: palette,
            increasedContrast: currentConfiguration.increasedContrast
        )
        let accent = TimelineSpeakerChrome.userAccent(from: palette)
        accentBar.backgroundColor = accent
        accentBar.isHidden = accent == nil
        youCaption.text = String(localized: "You")
        youCaption.textColor = palette.ui.userMessageText
        youCaption.isHidden = !currentConfiguration.differentiateWithoutColor
        youCaption.isAccessibilityElement = false
        youCaption.accessibilityLabel = nil
        youCaption.accessibilityIdentifier = "chat.user.you-caption"
        if currentConfiguration.increasedContrast {
            bubbleContainer.layer.borderWidth = TimelineSpeakerChrome.increasedContrastBorderWidth
            bubbleContainer.layer.borderColor = TimelineSpeakerChrome
                .increasedContrastBorder(from: palette).cgColor
        } else {
            bubbleContainer.layer.borderWidth = 0
            bubbleContainer.layer.borderColor = nil
        }
        outerStack.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: TimelineSpeakerChrome.userTurnSpacingAbove,
            leading: 0,
            bottom: 0,
            trailing: 0
        )
    }

    // MARK: - Conversation chrome

    /// Standard rows are a full-width card with a `\u{276F}` prompt glyph.
    /// Conversation rows are a trailing bubble that hugs short text and wraps
    /// at `ChatTimelineChromeStyle.userBubbleMaxWidth`.
    private func applyChromeGeometry() {
        let style = currentConfiguration.chromeStyle
        let isConversation = style == .conversation
        let bubble = style.userBubble
        // Only the user's own messages trail; another session's sit on the leading side.
        outerStack.alignment = isConversation
            ? (currentConfiguration.agentMessage == nil ? .trailing : .leading)
            : .fill
        bubbleContainer.shape = bubble.shape
        bubbleStackEdges?.inset(by: bubble.padding)
        // An agent card spans the row in every style: reports carry tables and wide
        // code, and the conversation cap clipped them. It still sits leading-aligned.
        // A card that fits may hug, so one that folds — or that holds a table or code
        // block — is held at the full width in both states and never changes width.
        let isAgentCard = currentConfiguration.agentMessage != nil
        let isConversationUser = self.isConversationUser
        let hasBlocks = !extraMarkdownTextViews.isEmpty || !tableBlockViews.isEmpty
        let spansRow = isAgentCard && (currentConfiguration.agentMessage?.canExpand == true || hasBlocks)
        if !isConversationUser {
            conversationBubbleWidthConstraint?.isActive = false
        }
        agentCardFullWidthConstraint?.isActive = isConversation && spansRow
        conversationImageStripMaxWidthConstraint?.isActive = isConversation
        imageStrip.applyChrome(isConversation: isConversation, isConversationUser: isConversationUser)
        attachmentBadgeSpacer.isHidden = !isConversationUser
        let hasExtraBlocks = hasBlocks || !currentConfiguration.context.isEmpty || currentConfiguration.askRecap != nil
        conversationNaturalContentWidth = isConversationUser ? naturalConversationContentWidth(hasExtraBlocks: hasExtraBlocks) : nil
        if isConversation {
            updateConversationBubbleWidth(rowWidth: bounds.width)
        }
    }

    private func naturalConversationContentWidth(hasExtraBlocks: Bool) -> CGFloat? {
        guard !hasExtraBlocks else { return nil }
        var maxWidth: CGFloat = 0
        if !textRow.isHidden, let text = messageTextView.attributedText, text.length > 0 {
            let rect = text.boundingRect(
                with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
            // One point of slack so rounding never wraps the last word.
            maxWidth = max(maxWidth, rect.width.rounded(.up) + 1)
        }
        if !pathPillRow.isHidden {
            for pill in pathPillRow.arrangedSubviews where !pill.isHidden {
                maxWidth = max(maxWidth, pill.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width.rounded(.up) + 1)
            }
        }
        if !attachmentBadgeRow.isHidden {
            let badges = attachmentBadgeRow.arrangedSubviews.filter { $0 !== attachmentBadgeSpacer && !$0.isHidden }
            if !badges.isEmpty {
                let width = badges.reduce(CGFloat(0)) {
                    $0 + $1.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width.rounded(.up)
                } + CGFloat(max(0, badges.count - 1)) * attachmentBadgeRow.spacing
                maxWidth = max(maxWidth, width + 1)
            }
        }
        if !youCaption.isHidden {
            maxWidth = max(maxWidth, youCaption.intrinsicContentSize.width.rounded(.up) + 1)
        }
        return maxWidth > 0 ? maxWidth : nil
    }

    private func updateConversationBubbleWidth(rowWidth: CGFloat) {
        let style = currentConfiguration.chromeStyle
        guard style == .conversation,
              currentConfiguration.agentMessage == nil,
              let constraint = conversationBubbleWidthConstraint,
              rowWidth.isFinite, rowWidth > 0,
              let maxWidth = style.userBubbleMaxWidth(rowWidth: rowWidth) else {
            return
        }
        let width: CGFloat
        if let natural = conversationNaturalContentWidth {
            let padding = style.userBubble.padding
            width = min(maxWidth, natural + padding.leading + padding.trailing)
        } else {
            width = maxWidth
        }
        if constraint.constant != width {
            constraint.constant = width
        }
        if !constraint.isActive {
            constraint.isActive = true
        }
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        updateConversationBubbleWidth(rowWidth: targetSize.width)
        return super.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: horizontalFittingPriority,
            verticalFittingPriority: verticalFittingPriority
        )
    }

    override func layoutSubviews() {
        updateConversationBubbleWidth(rowWidth: bounds.width)
        super.layoutSubviews()
        if bounds.width > 0 {
            imageStrip.scrollToTrailingEdgeIfNeeded()
        }
    }

    fileprivate static func displayText(for rawText: String) -> (text: String, wasTruncated: Bool) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("", false)
        }

        var text = trimmed
        var wasTruncated = false

        if text.count > Self.maxDisplayCharacters {
            text = String(text.prefix(Self.maxDisplayCharacters))
            wasTruncated = true
        }

        if let lineTrimmed = truncatedToMaxLines(text, maxLines: Self.maxDisplayLines) {
            text = lineTrimmed
            wasTruncated = true
        }

        guard wasTruncated else {
            return (text, false)
        }

        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (normalized + Self.truncatedDisplaySuffix, true)
    }

    private static func truncatedToMaxLines(_ text: String, maxLines: Int) -> String? {
        guard maxLines > 0 else {
            return ""
        }

        var lineCount = 1
        var index = text.startIndex

        while index < text.endIndex {
            if text[index].isNewline {
                lineCount += 1
                if lineCount > maxLines {
                    return String(text[..<index])
                }
            }
            index = text.index(after: index)
        }

        return nil
    }

    private static func totalBase64CharacterCount(for images: [ImageAttachment]) -> Int {
        images.reduce(into: 0) { partialResult, image in
            partialResult += image.data.count
        }
    }

    private func applyMarkdownBody(_ text: String, palette: ThemePalette) {
        let inputs = MarkdownBodyInputs(
            itemID: currentConfiguration.itemID,
            text: text,
            themeID: ThemeRuntimeState.currentThemeID(),
            textColor: bodyTextColor(palette),
            typographyRevision: AppFont.revision,
            origin: currentConfiguration.origin
        )
        guard inputs != renderedMarkdownBody else { return }
        renderedMarkdownBody = inputs
        messageTextView.textColor = inputs.textColor
        messageTextView.font = AppFont.messageBody

        guard !text.isEmpty else {
            clearExtraMarkdownViews()
            messageTextView.attributedText = nil
            messageTextView.isHidden = true
            return
        }

        let pieces = PathLooks(in: text).applied(to: FlatSegment.renderMarkdownPieces(
            text,
            defaultTextColor: bodyTextColor(palette),
            palette: palette,
            linkingPathsFrom: currentConfiguration.origin
        ))
        NamedPaths.shared.shows(self)
        let hasTable = pieces.contains {
            if case .table = $0 { return true }
            return false
        }
        guard hasTable else {
            clearExtraMarkdownViews()
            if case .attributed(let attributed) = pieces.first {
                messageTextView.attributedText = attributed
            } else {
                messageTextView.attributedText = nil
            }
            messageTextView.isHidden = (messageTextView.attributedText?.length ?? 0) == 0
            return
        }

        // The primary text view never leaves `bodyStack`: it stays the first
        // arranged subview and is hidden when the body opens with a table. Taking
        // it out while hidden (a folded agent card) and re-adding it shown left the
        // stack's zero-height hiding constraint behind, so the opened card laid its
        // table over the first paragraph.
        clearExtraMarkdownViews()
        messageTextView.attributedText = nil
        messageTextView.isHidden = true

        for (index, piece) in pieces.enumerated() {
            switch piece {
            case .attributed(let attributed):
                if index == 0 {
                    messageTextView.attributedText = attributed
                    messageTextView.isHidden = false
                } else {
                    let extra = VerticalPanPassthroughTextView()
                    configureMarkdownTextView(extra)
                    extra.attributedText = attributed
                    extra.textColor = bodyTextColor(palette)
                    bodyStack.addArrangedSubview(extra)
                    extraMarkdownTextViews.append(extra)
                }

            case .table(let headers, let rows, let alignments):
                let table = NativeTableBlockView()
                table.rowFoldLimit = NativeTableBlockView.chatFoldRowLimit
                let origin = currentConfiguration.origin
                table.configureResourceReferenceScope(
                    serverID: origin.serverID, workspaceID: origin.workspaceID, sessionID: origin.sessionID
                )
                table.apply(headers: headers, rows: rows, alignments: alignments, palette: palette)
                bodyStack.addArrangedSubview(table)
                tableBlockViews.append(table)
            }
        }
    }

    /// A folded agent message shows its preview instead of the body, so the
    /// rendered Markdown goes; reopening it renders again from the message text.
    private func clearMarkdownBody() {
        renderedMarkdownBody = nil
        clearExtraMarkdownViews()
        messageTextView.attributedText = nil
        messageTextView.isHidden = true
        messageTextView.isSelectable = false
    }

    private func clearExtraMarkdownViews() {
        for view in extraMarkdownTextViews {
            bodyStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for view in tableBlockViews {
            bodyStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        extraMarkdownTextViews.removeAll()
        tableBlockViews.removeAll()
    }

    /// The body's text views, the primary one and each extra block after a table, share one setup.
    private func configureMarkdownTextView(_ textView: VerticalPanPassthroughTextView) {
        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = false
        textView.isScrollEnabled = false
        textView.isSelectable = false
        textView.delegate = textLinkDelegate
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.lineBreakMode = .byWordWrapping
        textView.adjustsFontForContentSizeCategory = true
        textView.font = AppFont.messageBody
    }

    private func updateReviewCommentSelectionPolicy() {
        let selectionEnabled = isReviewCommentSelectionEnabled
        messageTextView.isSelectable = selectionEnabled && !messageTextView.isHidden
        for textView in extraMarkdownTextViews {
            textView.isSelectable = selectionEnabled && !textView.isHidden
        }
        // An agent message's own text is not selectable, so it must not eat the
        // tap that folds the card. Review-comment selection keeps the text view's
        // touches, exactly as the row had them before the card existed.
        if currentConfiguration.agentMessage != nil {
            messageTextView.isUserInteractionEnabled = selectionEnabled
            for textView in extraMarkdownTextViews {
                textView.isUserInteractionEnabled = selectionEnabled
            }
        } else {
            messageTextView.isUserInteractionEnabled = true
            for textView in extraMarkdownTextViews {
                textView.isUserInteractionEnabled = true
            }
        }
        let tableContext = currentConfiguration.interactionContext?.sourceContext(
            surface: .userMessage,
            sourceLabel: PromptContextItem.chatMessageTitle(currentConfiguration.text),
            timelineItemId: currentConfiguration.itemID
        )
        for table in tableBlockViews {
            table.configureReviewCommentSelection(
                router: currentConfiguration.interactionContext?.reviewCommentSelectionRouter,
                sourceContext: tableContext
            )
        }
    }

    fileprivate static func filteredAttachmentBadges(
        _ badges: [UserMessageAttachmentBadge],
        images: [ImageAttachment],
        inlineImagePathPills: [UserMessagePathPill],
        pathPills: [UserMessagePathPill]
    ) -> [UserMessageAttachmentBadge] {
        let hasVisibleInlineImages = !images.isEmpty || !inlineImagePathPills.isEmpty
        let hasVisibleUploadedFilePills = pathPills.contains { $0.kind == .uploadedFile }

        return badges.filter { badge in
            switch badge.kind {
            case .photos:
                return !hasVisibleInlineImages
            case .uploadedFiles:
                return !hasVisibleUploadedFilePills
            }
        }
    }

    private func updateAttachmentBadges(_ badges: [UserMessageAttachmentBadge], palette: ThemePalette) {
        clearArrangedSubviews(in: attachmentBadgeRow)

        attachmentBadgeRow.isHidden = badges.isEmpty
        guard !badges.isEmpty else { return }

        var lastBadge: UIView?
        for badge in badges {
            let badgeView = makeCapsuleView(
                prefix: nil,
                text: badge.label,
                symbolName: badge.symbolName,
                tint: palette.ui.userMessageText.withAlphaComponent(0.72),
                background: palette.ui.bg.withAlphaComponent(0.35),
                textColor: palette.ui.userMessageText.withAlphaComponent(0.9),
                font: AppFont.systemSmall,
                monospaced: false
            )
            badgeView.setContentHuggingPriority(.required, for: .horizontal)
            attachmentBadgeRow.addArrangedSubview(badgeView)
            lastBadge = badgeView
        }
        if let lastBadge { attachmentBadgeRow.setCustomSpacing(0, after: lastBadge) }
        attachmentBadgeRow.addArrangedSubview(attachmentBadgeSpacer)
        attachmentBadgeSpacer.isHidden = !isConversationUser
    }

    private func updatePathPills(_ pathPills: [UserMessagePathPill], palette: ThemePalette) {
        clearArrangedSubviews(in: pathPillRow)

        pathPillRow.isHidden = pathPills.isEmpty
        guard !pathPills.isEmpty else { return }

        for pill in pathPills {
            // No 10% hue wash: Dark Increase Contrast fill is already ~4.7:1
            // with userMessageText; a 10% overlay drops below 4.5:1. Pills
            // differ by symbol and prefix, not color.
            let chrome = UserTimelinePathPillChrome.glyphAndTextColor(for: pill.kind, palette: palette)
            let pillView = makeCapsuleView(
                prefix: pill.prefix,
                text: pill.label,
                symbolName: pill.symbolName,
                tint: chrome,
                background: .clear,
                textColor: chrome,
                font: AppFont.monoSmall,
                monospaced: true,
                tappable: true
            )
            pillView.accessibilityIdentifier = "chat.user.path-pill.\(pill.path)"
            pillView.accessibilityLabel = "\(pill.prefix) \(pill.label)"
            pillView.accessibilityTraits = .button
            pillView.isAccessibilityElement = true
            if let control = pillView as? UIControl {
                control.addAction(UIAction { [weak self] _ in
                    self?.openPathPill(pill)
                }, for: .touchUpInside)
                if pill.timelineDestination == .workspaceFileBrowser {
                    PaneOpenMenu.attach(to: control) { [weak self] in self?.openPathPill(pill, placement: $0) }
                }
            }
            pathPillRow.addArrangedSubview(pillView)
        }
    }

    private struct ContextCardInputs: Equatable {
        let items: [PromptContextItem]
        let itemID: String?
        let themeID: ThemeID
        let opens: Bool
        /// A picture can be had: not before the chat has its server's client.
        let fetches: Bool
        let typographyRevision: UInt64
    }

    /// One card per place, in full: where, the selected text, and the note. Ids are
    /// `chat.timeline.user.<itemID>.context.<comment id>` (the index for an item without one).
    private func updateContextCards(_ items: [PromptContextItem], palette: ThemePalette) {
        let inputs = ContextCardInputs(
            items: items,
            itemID: currentConfiguration.itemID,
            themeID: ThemeRuntimeState.currentThemeID(),
            opens: currentConfiguration.onOpenContextItem != nil,
            fetches: currentConfiguration.fetchSessionAttachment != nil,
            typographyRevision: AppFont.revision
        )
        contextCardStack.isHidden = items.isEmpty
        guard inputs != renderedContextCards else { return }
        renderedContextCards = inputs
        clearArrangedSubviews(in: contextCardStack)
        let scope = currentConfiguration.itemID.map { "chat.timeline.user.\($0).context" }
        let open: PromptContextCardView.Open? = inputs.opens
            ? { [weak self] item, sourceView in self?.currentConfiguration.onOpenContextItem?(item, sourceView) }
            : nil
        for (index, item) in items.enumerated() {
            if let thing = item.thing {
                contextCardStack.addArrangedSubview(ThingCardView(
                    card: thing,
                    identifier: currentConfiguration.itemID.map { "chat.timeline.user.\($0).thing.\(index)" },
                    textColor: palette.ui.userMessageText,
                    palette: palette,
                    sessionId: currentConfiguration.origin.sessionID,
                    fetchStill: currentConfiguration.fetchSessionAttachment.map { fetch in { try await fetch($0, nil) } }
                ))
                continue
            }
            contextCardStack.addArrangedSubview(PromptContextCardView(
                item: item,
                identifier: scope.map { "\($0).\(item.id ?? String(index))" },
                textColor: palette.ui.userMessageText,
                palette: palette,
                onOpen: open
            ))
        }
    }

    private func clearArrangedSubviews(in stackView: UIStackView) {
        for view in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private func openPathPill(_ pill: UserMessagePathPill, placement: PaneOpenPlacement = .here) {
        currentConfiguration.onOpenPathPill?(pill, self, placement)
    }

    private func makeCapsuleView(
        prefix: String?,
        text: String,
        symbolName: String,
        tint: UIColor,
        background: UIColor,
        textColor: UIColor,
        font: UIFont,
        monospaced: Bool,
        tappable: Bool = false
    ) -> UIView {
        let container: UIView = tappable ? PathPillControl() : UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = background
        container.layer.cornerRadius = 11
        container.layer.borderWidth = 1
        container.layer.borderColor = tint.withAlphaComponent(0.22).cgColor
        container.clipsToBounds = true

        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 4
        // The control itself takes the touch: a hit on the stack inside it never reached the
        // control's tracking, so a tap on the pill did nothing.
        stack.isUserInteractionEnabled = false

        let icon = UIImageView(image: UIImage(systemName: symbolName))
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.tintColor = tint
        icon.contentMode = .scaleAspectFit
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 12),
            icon.heightAnchor.constraint(equalToConstant: 12),
        ])
        stack.addArrangedSubview(icon)

        if let prefix, !prefix.isEmpty {
            let prefixLabel = UILabel()
            prefixLabel.translatesAutoresizingMaskIntoConstraints = false
            prefixLabel.font = AppFont.systemSmall
            prefixLabel.textColor = tint
            prefixLabel.text = prefix
            prefixLabel.adjustsFontForContentSizeCategory = true
            stack.addArrangedSubview(prefixLabel)
        }

        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = font
        label.textColor = textColor
        label.text = text
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingMiddle
        label.adjustsFontForContentSizeCategory = true
        if monospaced {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        stack.addArrangedSubview(label)

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 5),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -5),
        ])
        return container
    }
}

/// The menu of a plugin's message; any other message copies by selecting its text.
extension UserTimelineRowContentView: TimelineRowInteractionProvider {
    var copyableText: String? {
        currentConfiguration.agentMessage?.origin.source == nil ? nil : currentConfiguration.text
    }

    var interactionFeedbackView: UIView { bubbleContainer }

    var additionalMenuActions: [UIAction] {
        guard let text = copyableText else { return [] }
        return [
            UIAction(title: String(localized: "Open Full Screen"), image: .icon(.actionFullScreen)) { [weak self] _ in
                guard let self else { return }
                ToolTimelineRowPresentationHelpers.presentFullScreenContent(
                    .terminal(content: text, command: nil), from: self, source: currentConfiguration.agentMessage?.readerSource
                )
            }
        ]
    }
}

extension UserTimelineRowContentView: PathShowing {
    func linkPaths(by look: (ResourceReference) -> PathLook) {
        linkPathsBelow(by: look)
    }
}
