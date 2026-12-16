import UIKit

/// A small header button that still takes a 44 pt touch: the hit area grows past the visible
/// bounds, as far as the views that hold it let a touch reach.
final class MinimumHitTargetButton: UIButton {
    private static let minimumHitTarget: CGFloat = 44

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let horizontalInset = min(0, (bounds.width - Self.minimumHitTarget) / 2)
        let verticalInset = min(0, (bounds.height - Self.minimumHitTarget) / 2)
        return bounds.insetBy(dx: horizontalInset, dy: verticalInset).contains(point)
    }
}

/// Code block container with language badge, copy button, and syntax highlighting.
///
/// Owns highlight scheduling so parking this view off
/// `AssistantMarkdownSegmentApplier` (full-screen markdown reader) cannot
/// cancel color work. The applier only passes a scheduling policy.
final class NativeCodeBlockView: UIView {
    enum HighlightScheduling: Equatable, Sendable {
        case none
        case asynchronous
        case synchronous
    }

    private var reviewCommentSelectionRouter: ReviewCommentSelectionRouter?
    private var reviewCommentSourceContext: ReviewCommentSourceContext?

    private let headerStack: UIStackView = {
        let sv = UIStackView()
        sv.axis = .horizontal
        sv.alignment = .center
        sv.spacing = 8
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    private let languageLabel: UILabel = {
        let l = UILabel()
        l.font = AppFont.mono
        l.lineBreakMode = .byTruncatingTail
        l.accessibilityIdentifier = "markdown.codeBlock.language"
        l.translatesAutoresizingMaskIntoConstraints = false
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }()

    private let wrapButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: CodeWrapControl.symbolName)
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: 12, weight: .regular
        )
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        let button = MinimumHitTargetButton(type: .system)
        button.configuration = config
        button.accessibilityIdentifier = "markdown.codeBlock.wrap"
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 28),
            button.heightAnchor.constraint(equalToConstant: 28),
        ])
        return button
    }()

    /// Hidden until a host sets `onExpand`: only a host that can open the text full screen shows it.
    private let expandButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: 10, weight: .regular
        )
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        let button = MinimumHitTargetButton(type: .system)
        button.configuration = config
        button.isHidden = true
        button.accessibilityIdentifier = "markdown.codeBlock.expand"
        button.accessibilityLabel = String(localized: "Open full screen")
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 28),
            button.heightAnchor.constraint(equalToConstant: 28),
        ])
        return button
    }()

    private let copyButton: UIButton = {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "doc.on.doc")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: 10, weight: .regular
        )
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        let button = MinimumHitTargetButton(type: .system)
        button.configuration = config
        button.accessibilityIdentifier = "markdown.codeBlock.copy"
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 28),
            button.heightAnchor.constraint(equalToConstant: 28),
        ])
        return button
    }()

    private let codeScrollView: HorizontalPanPassthroughScrollView = {
        let sv = HorizontalPanPassthroughScrollView()
        sv.showsHorizontalScrollIndicator = false
        sv.showsVerticalScrollIndicator = false
        sv.alwaysBounceVertical = false
        sv.bounces = false
        sv.isDirectionalLockEnabled = true
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    private let codeLabel: BaselineSafeTextView = {
        let tv = BaselineSafeTextView()
        tv.isEditable = false
        tv.isScrollEnabled = false
        tv.isSelectable = false
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.backgroundColor = .clear
        tv.accessibilityIdentifier = "markdown.codeBlock.text"
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.setContentCompressionResistancePriority(.required, for: .horizontal)
        return tv
    }()

    private let headerBackground = UIView()
    /// Compact blocks drop the language/wrap/copy header and tighten padding, so a
    /// capped preview shows the first lines of code instead of chrome.
    private var isCompact = false
    private var codeTopBelowHeader: NSLayoutConstraint?
    private var codeTopAtEdge: NSLayoutConstraint?
    private var labelInsetConstraints: [NSLayoutConstraint] = []
    private var labelHeightInset: NSLayoutConstraint?
    private var currentCode: String = ""
    private var currentLanguage: String?
    private var highlightedText: NSAttributedString?
    private var currentPalette: ThemePalette?
    private var currentThemeID: ThemeID = ThemeRuntimeState.currentThemeID()
    private var desiredHighlightIdentity: SyntaxHighlightIdentity?
    private var installedHighlightIdentity: SyntaxHighlightIdentity?
    private var highlightTask: Task<Void, Never>?
    private var isLineWrappingEnabled = false
    private var startedWrapped = false
    private var onExpand: (() -> Void)?
    private var measuredUnwrappedCodeWidth: CGFloat = 0
    /// While an open fence streams, the code the label shows, which the next tick appends to.
    private var streamedCode: StreamedCode?
    /// Pretty-printed JSON shown while wrap is on. `currentCode` stays original.
    private var displayedPrettyJSON: String?
    private var prettyHighlightTask: Task<Void, Never>?
    #if DEBUG
    nonisolated(unsafe) static var highlightDelayForTesting: Duration?
    private(set) var debugHighlightWorkCountForTesting = 0
    #endif

    /// Horizontal padding around the text view inside `codeScrollView`.
    static let codeHorizontalPadding: CGFloat = 24

    /// The label's width while unwrapped: the measured code width, so the
    /// scroll view can pan horizontally.
    private var codeLabelWidthConstraint: NSLayoutConstraint?
    /// The label's width while wrapped: the viewport's, solved with everything
    /// else, so the wrapped height is right in the pass that sets the width. A
    /// width set from `layoutSubviews` instead came after the ancestors were laid
    /// out, and they kept the height wrapped at an earlier, narrower width.
    private var wrappedLabelWidthConstraint: NSLayoutConstraint?

    private lazy var longPressCopyGesture: UILongPressGestureRecognizer = {
        UILongPressGestureRecognizer(target: self, action: #selector(longPressCopy(_:)))
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        highlightTask?.cancel()
        prettyHighlightTask?.cancel()
    }

    private func setupViews() {
        accessibilityIdentifier = "markdown.codeBlock"
        layer.cornerRadius = 8
        layer.borderWidth = 1
        clipsToBounds = true

        headerBackground.translatesAutoresizingMaskIntoConstraints = false
        addSubview(headerBackground)
        addSubview(headerStack)

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerStack.addArrangedSubview(languageLabel)
        headerStack.addArrangedSubview(spacer)
        headerStack.addArrangedSubview(expandButton)
        headerStack.addArrangedSubview(wrapButton)
        headerStack.addArrangedSubview(copyButton)

        addSubview(codeScrollView)
        codeScrollView.addSubview(codeLabel)

        expandButton.addTarget(self, action: #selector(expandTapped), for: .touchUpInside)
        wrapButton.addTarget(self, action: #selector(wrapTapped), for: .touchUpInside)
        copyButton.addTarget(self, action: #selector(copyTapped), for: .touchUpInside)
        codeLabel.delegate = self
        codeScrollView.addGestureRecognizer(longPressCopyGesture)

        let widthConstraint = codeLabel.widthAnchor.constraint(equalToConstant: 0)
        codeLabelWidthConstraint = widthConstraint
        wrappedLabelWidthConstraint = codeLabel.widthAnchor.constraint(
            equalTo: codeScrollView.frameLayoutGuide.widthAnchor, constant: -Self.codeHorizontalPadding
        )

        NSLayoutConstraint.activate([
            headerBackground.topAnchor.constraint(equalTo: topAnchor),
            headerBackground.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBackground.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBackground.bottomAnchor.constraint(equalTo: headerStack.bottomAnchor),

            headerStack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            headerStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            headerStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            codeScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            codeScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            codeScrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            widthConstraint,
        ])

        let belowHeader = codeScrollView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 6)
        let atEdge = codeScrollView.topAnchor.constraint(equalTo: topAnchor)
        codeTopBelowHeader = belowHeader
        codeTopAtEdge = atEdge
        belowHeader.isActive = true
        let heightInset = codeLabel.heightAnchor.constraint(equalTo: codeScrollView.frameLayoutGuide.heightAnchor, constant: -24)
        labelHeightInset = heightInset
        labelInsetConstraints = [
            codeLabel.topAnchor.constraint(equalTo: codeScrollView.contentLayoutGuide.topAnchor, constant: 12),
            codeLabel.leadingAnchor.constraint(equalTo: codeScrollView.contentLayoutGuide.leadingAnchor, constant: 12),
            codeLabel.trailingAnchor.constraint(equalTo: codeScrollView.contentLayoutGuide.trailingAnchor, constant: -12),
            codeLabel.bottomAnchor.constraint(equalTo: codeScrollView.contentLayoutGuide.bottomAnchor, constant: -12),
        ]
        NSLayoutConstraint.activate(labelInsetConstraints + [heightInset])
    }

    private func setCompact(_ compact: Bool) {
        guard compact != isCompact else { return }
        isCompact = compact
        headerBackground.isHidden = compact
        headerStack.isHidden = compact
        codeTopBelowHeader?.isActive = !compact
        codeTopAtEdge?.isActive = compact
        let inset: CGFloat = compact ? 8 : 12
        // top, leading, trailing, bottom
        let signs: [CGFloat] = [1, 1, -1, -1]
        for (constraint, sign) in zip(labelInsetConstraints, signs) {
            constraint.constant = sign * inset
        }
        labelHeightInset?.constant = -2 * inset
        invalidateIntrinsicContentSize()
    }

    /// Configure chrome for an embedded async-render placeholder whose code
    /// path may never call `apply` before the graphical result replaces it.
    func prepareForGraphicalPlaceholder() {
        updateWrapButton()
    }

    func configureReviewCommentSelection(
        router: ReviewCommentSelectionRouter?,
        sourceContext: ReviewCommentSourceContext?
    ) {
        reviewCommentSelectionRouter = router
        reviewCommentSourceContext = sourceContext
        let selectionEnabled = router != nil && sourceContext != nil
        codeLabel.isSelectable = selectionEnabled
        longPressCopyGesture.isEnabled = !selectionEnabled
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        if isLineWrappingEnabled {
            let hasTargetWidth = targetSize.width.isFinite
                && targetSize.width > Self.codeHorizontalPadding
            let targetWidth = hasTargetWidth ? targetSize.width : nil
            updateTextContainerForCurrentWrapping(width: wrappedCodeWidth(availableWidth: targetWidth))
            codeLabel.invalidateIntrinsicContentSize()
        }

        return super.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: horizontalFittingPriority,
            verticalFittingPriority: verticalFittingPriority
        )
    }

    /// Shows `code`. An open fence (`isOpen`) that only grew since the last apply
    /// appends its new code (`appendStreamedCode`) instead of building the whole text.
    func apply(
        language: String?,
        code: String,
        palette: ThemePalette,
        isOpen: Bool,
        themeID: ThemeID = ThemeRuntimeState.currentThemeID(),
        highlightScheduling: HighlightScheduling = .none,
        isCompact compact: Bool = false
    ) {
        setCompact(compact)
        currentPalette = palette
        currentThemeID = themeID
        backgroundColor = palette.ui.bgDark
        headerBackground.backgroundColor = palette.ui.bgHighlight
        layer.borderColor = palette.ui.mdCodeBlockBorder.withAlphaComponent(0.5).cgColor

        languageLabel.text = language ?? "code"
        languageLabel.textColor = palette.ui.comment
        expandButton.tintColor = palette.ui.fgDim
        copyButton.tintColor = palette.ui.fgDim
        updateWrapButton()

        let prettyJSONBeforeApply = displayedPrettyJSON
        defer {
            if prettyJSONBeforeApply != displayedPrettyJSON {
                invalidateTimelineLayout()
            }
        }

        let identity = SyntaxHighlightIdentity(code: code, language: language, themeID: themeID)
        if desiredHighlightIdentity != identity {
            highlightTask?.cancel()
            highlightTask = nil
        }
        desiredHighlightIdentity = identity
        let font = AppFont.monoMedium

        if identity == installedHighlightIdentity, let highlighted = highlightedText {
            currentCode = code
            currentLanguage = language
            if isPrettyJSONDisplayActive {
                _ = presentPrettyJSONIfEligible(recolor: false)
            } else {
                codeLabel.attributedText = highlighted
            }
            applyCurrentLineWrapping(resetHorizontalOffset: false)
            return
        }

        let contentChanged = code != currentCode || language != currentLanguage
        // Another block's code in this view: its author's `startWrapped` applies again.
        if contentChanged { startedWrapped = false }
        if isOpen, language == currentLanguage,
           appendStreamedCode(code, after: currentCode, language: language, font: font, palette: palette) {
            currentCode = code
            scheduleHighlightIfNeeded(scheduling: highlightScheduling)
            return
        }
        currentCode = code
        currentLanguage = language

        if contentChanged || highlightedText == nil {
            highlightedText = nil
            installedHighlightIdentity = nil
            streamedCode = nil
            if !presentPrettyJSONIfEligible(recolor: false) {
                codeLabel.font = font
                codeLabel.textColor = palette.ui.fg
                codeLabel.attributedText = Self.plainCode(code, isDiff: isDiff(language), font: font, palette: palette)
                if isOpen {
                    let empty = StreamedCode(font: font, palette: ObjectIdentifier(palette.uiCache))
                    streamedCode = Self.replacingLastLine(of: empty, with: code as NSString).code
                }
            }
            updateMeasuredCodeWidth(NSAttributedString(string: code, attributes: [.font: font]))
        } else {
            if isLineWrappingEnabled {
                _ = presentPrettyJSONIfEligible(recolor: true)
            }
            applyCurrentLineWrapping(resetHorizontalOffset: false)
        }

        scheduleHighlightIfNeeded(scheduling: highlightScheduling)
    }

    private func isDiff(_ language: String?) -> Bool {
        language.map { SyntaxLanguage.detect($0) == .diff } ?? false
    }

    /// `code` before any highlight: the theme's text color, a diff's added and
    /// removed lines in theirs. A full build and a streamed append both draw
    /// through it, so appended text is what a fresh build would show there.
    private static func plainCode(
        _ code: String,
        isDiff: Bool,
        font: UIFont,
        palette: ThemePalette
    ) -> NSAttributedString {
        let text = NSMutableAttributedString(string: code, attributes: [
            .font: font,
            .foregroundColor: palette.ui.fg,
        ])
        if isDiff { paintDiffLines(in: text, palette: palette) }
        return text
    }

    /// An open fence's code as the label shows it (`plainCode`), split where its
    /// last line starts. The lines before that end in a newline, so code a later
    /// tick adds cannot change them; the last line can still grow, and a diff
    /// colors it by how it starts.
    private struct StreamedCode {
        let font: UIFont
        /// The palette's `uiCache`, whose colors the text was drawn in.
        let palette: ObjectIdentifier
        /// The code's length in UTF-16, which is the label text's.
        var length = 0
        /// Where the last line starts, in UTF-16.
        var lastLineStart = 0
        /// The widest line before `lastLineStart`, unrounded.
        var finishedWidth: CGFloat = 0
    }

    /// `code` with `tail`, the code from its last line on, in place of that line,
    /// and the new last line. Only the tail is measured.
    private static func replacingLastLine(
        of code: StreamedCode,
        with tail: NSString
    ) -> (code: StreamedCode, lastLine: String) {
        let newline = tail.range(of: "\n", options: .backwards)
        let split = newline.location == NSNotFound ? 0 : NSMaxRange(newline)
        var next = code
        next.length = code.lastLineStart + tail.length
        next.lastLineStart = code.lastLineStart + split
        if split > 0 {
            next.finishedWidth = max(code.finishedWidth, widestLineWidth(tail.substring(to: split), font: code.font))
        }
        return (next, tail.substring(from: split))
    }

    /// Appends what an open fence's code gained since the label showed `previous`.
    /// The text from the last line on is replaced (it may have grown, or changed
    /// color in a diff), and only those lines are laid out and measured for the
    /// width. False, changing nothing, when the label does not show `previous` as
    /// `streamedCode` recorded it in this font and palette, or `code` does not
    /// start with it: the caller then builds the whole text.
    private func appendStreamedCode(
        _ code: String,
        after previous: String,
        language: String?,
        font: UIFont,
        palette: ThemePalette
    ) -> Bool {
        guard let shown = streamedCode,
              shown.font == font,
              shown.palette == ObjectIdentifier(palette.uiCache),
              codeLabel.textStorage.length == shown.length,
              code.utf8.count >= previous.utf8.count,
              code.utf8.starts(with: previous.utf8)
        else { return false }
        guard code.utf8.count > previous.utf8.count else { return true }

        let tail = (code as NSString).substring(from: shown.lastLineStart)
        let (next, lastLine) = Self.replacingLastLine(of: shown, with: tail as NSString)
        let storage = codeLabel.textStorage
        storage.beginEditing()
        storage.replaceCharacters(
            in: NSRange(location: shown.lastLineStart, length: shown.length - shown.lastLineStart),
            with: Self.plainCode(tail, isDiff: isDiff(language), font: font, palette: palette)
        )
        storage.endEditing()
        streamedCode = next
        // After a newline the last line is measured as a text's last line, as the full build
        // measures it: there its trailing spaces take no width, on a line alone they do.
        let lastLineWidth = Self.widestLineWidth(next.lastLineStart > 0 ? "\n" + lastLine : lastLine, font: font)
        measuredUnwrappedCodeWidth = max(1, ceil(max(next.finishedWidth, lastLineWidth)))

        if !isLineWrappingEnabled {
            codeLabelWidthConstraint?.constant = measuredUnwrappedCodeWidth
        }
        // TextKit 1 invalidated only the replaced lines: this lays out just those.
        codeLabel.layoutManager.ensureLayout(for: codeLabel.textContainer)
        codeLabel.invalidateIntrinsicContentSize()
        codeScrollView.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        superview?.setNeedsLayout()
        return true
    }

    /// How wide `text`'s widest line lays out, unrounded.
    private static func widestLineWidth(_ text: NSAttributedString) -> CGFloat {
        text.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin],
            context: nil
        ).width
    }

    private static func widestLineWidth(_ text: String, font: UIFont) -> CGFloat {
        widestLineWidth(NSAttributedString(string: text, attributes: [.font: font]))
    }

    /// Added and removed lines of a `diff` block take the theme's diff colors
    /// (the ones the edit-tool diff uses), over whatever the highlighter painted.
    /// File headers (`+++` / `---`) keep the highlighter's colors.
    private static func paintDiffLines(in text: NSMutableAttributedString, palette: ThemePalette) {
        let added = palette.ui.diffAdded
        let removed = palette.ui.diffRemoved
        let source = text.string as NSString
        source.enumerateSubstrings(
            in: NSRange(location: 0, length: source.length),
            options: [.byLines, .substringNotRequired]
        ) { _, range, _, _ in
            guard range.length > 0 else { return }
            let line = source.substring(with: range)
            let color: UIColor
            if line.hasPrefix("+"), !line.hasPrefix("+++") {
                color = added
            } else if line.hasPrefix("-"), !line.hasPrefix("---") {
                color = removed
            } else {
                return
            }
            text.addAttribute(.foregroundColor, value: color, range: range)
        }
    }

    var hasCurrentHighlight: Bool {
        installedHighlightIdentity == desiredHighlightIdentity && highlightedText != nil
    }

    func applyHighlightedCode(
        _ highlighted: NSAttributedString,
        identity: SyntaxHighlightIdentity
    ) {
        guard identity == desiredHighlightIdentity else { return }

        let mutable = NSMutableAttributedString(attributedString: highlighted)
        let font = AppFont.monoMedium
        let fullRange = NSRange(location: 0, length: mutable.length)
        mutable.addAttribute(.font, value: font, range: fullRange)
        if isDiff(currentLanguage), let currentPalette {
            Self.paintDiffLines(in: mutable, palette: currentPalette)
        }
        highlightedText = mutable
        installedHighlightIdentity = identity
        streamedCode = nil

        if isPrettyJSONDisplayActive {
            measuredUnwrappedCodeWidth = max(1, ceil(Self.widestLineWidth(mutable)))
            return
        }

        codeLabel.attributedText = mutable
        updateMeasuredCodeWidth(mutable)
    }

    private func scheduleHighlightIfNeeded(scheduling: HighlightScheduling) {
        guard scheduling != .none else { return }
        guard let language = currentLanguage else { return }
        let syntaxLang = SyntaxLanguage.detect(language)
        guard syntaxLang != .unknown else { return }
        guard let identity = desiredHighlightIdentity else { return }
        guard !hasCurrentHighlight else { return }
        if let highlightTask, !highlightTask.isCancelled {
            return
        }

        let code = currentCode
        let themeID = identity.themeID
        #if DEBUG
        debugHighlightWorkCountForTesting += 1
        #endif

        if scheduling == .synchronous {
            applyHighlightedCode(
                SyntaxHighlighter.highlight(code, language: syntaxLang, themeID: themeID),
                identity: identity
            )
            return
        }

        highlightTask = Task { [weak self] in
            #if DEBUG
            if let delay = Self.highlightDelayForTesting {
                try? await Task.sleep(for: delay)
            }
            #endif
            guard !Task.isCancelled else { return }
            let wrapper = await Task.detached(priority: .userInitiated) {
                SendableNSAttributedString(
                    SyntaxHighlighter.highlight(code, language: syntaxLang, themeID: themeID)
                )
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.applyHighlightedCode(wrapper.value, identity: identity)
            }
        }
    }

    @objc private func wrapTapped() {
        setLineWrapping(!isLineWrappingEnabled, resetHorizontalOffset: true)
        invalidateTimelineLayout()
    }

    private func setLineWrapping(_ enabled: Bool, resetHorizontalOffset: Bool) {
        isLineWrappingEnabled = enabled
        updateWrapButton()
        if isLineWrappingEnabled {
            _ = presentPrettyJSONIfEligible(recolor: false)
        } else {
            restoreOriginalCodeIfPrettyWasShowing()
        }
        applyCurrentLineWrapping(resetHorizontalOffset: resetHorizontalOffset)
    }

    /// Wraps the lines of a block its author asked to open wrapped (a surface
    /// code node's `wrap`). Once per block: a later draw of the same code keeps
    /// the reader's own choice; other code in this view starts over.
    func startWrapped() {
        guard !startedWrapped else { return }
        startedWrapped = true
        guard !isLineWrappingEnabled else { return }
        setLineWrapping(true, resetHorizontalOffset: true)
    }

    /// Shows the header's expand button, which runs `action`, or hides it for nil. A host that
    /// can open this block's text full screen sets it; `identifier` scopes the button to the block.
    func configureExpand(identifier: String?, action: (() -> Void)?) {
        onExpand = action
        expandButton.isHidden = action == nil
        expandButton.accessibilityIdentifier = identifier ?? "markdown.codeBlock.expand"
    }

    @objc private func expandTapped() {
        onExpand?()
    }

    @objc private func copyTapped() {
        copyCodeAndShowFeedback()
    }

    @objc private func longPressCopy(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        copyCodeAndShowFeedback()
        showCopiedFlash()
    }

    private var isPrettyJSONDisplayActive: Bool {
        displayedPrettyJSON != nil && isLineWrappingEnabled
    }

    private func isJSONFenceLanguage(_ language: String?) -> Bool {
        language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "json"
    }

    private func prettyJSONForCurrentSource() -> String? {
        guard isLineWrappingEnabled, isJSONFenceLanguage(currentLanguage) else { return nil }
        return JSONPrettyPrinter.prettyPrinted(currentCode)
    }

    @discardableResult
    private func presentPrettyJSONIfEligible(recolor: Bool) -> Bool {
        guard let pretty = prettyJSONForCurrentSource() else {
            restoreOriginalCodeIfPrettyWasShowing()
            return false
        }
        let alreadyShowing = displayedPrettyJSON == pretty
            && (codeLabel.attributedText?.string == pretty || codeLabel.text == pretty)
        displayedPrettyJSON = pretty
        if !alreadyShowing || recolor {
            presentPrettyJSON(pretty)
        }
        return true
    }

    private func presentPrettyJSON(_ pretty: String) {
        prettyHighlightTask?.cancel()
        streamedCode = nil
        let font = AppFont.monoMedium
        let palette = currentPalette ?? ThemeRuntimeState.currentPalette()
        codeLabel.font = font
        codeLabel.textColor = palette.ui.fg
        codeLabel.attributedText = nil
        codeLabel.text = pretty

        let themeID = currentThemeID
        prettyHighlightTask = Task { @MainActor [weak self] in
            let wrapper = await Task.detached(priority: .userInitiated) {
                SendableNSAttributedString(
                    SyntaxHighlighter.highlight(pretty, language: .json, themeID: themeID)
                )
            }.value
            guard !Task.isCancelled else { return }
            self?.installPrettyJSONHighlight(wrapper.value, pretty: pretty)
        }
    }

    private func installPrettyJSONHighlight(_ highlighted: NSAttributedString, pretty: String) {
        guard isLineWrappingEnabled, displayedPrettyJSON == pretty else { return }
        let mutable = NSMutableAttributedString(attributedString: highlighted)
        let font = AppFont.monoMedium
        let fullRange = NSRange(location: 0, length: mutable.length)
        mutable.addAttribute(.font, value: font, range: fullRange)
        codeLabel.attributedText = mutable
        applyCurrentLineWrapping(resetHorizontalOffset: false)
    }

    private func restoreOriginalCodeIfPrettyWasShowing() {
        guard displayedPrettyJSON != nil else { return }
        prettyHighlightTask?.cancel()
        prettyHighlightTask = nil
        displayedPrettyJSON = nil

        let font = AppFont.monoMedium
        if let highlighted = highlightedText,
           installedHighlightIdentity == desiredHighlightIdentity {
            codeLabel.attributedText = highlighted
        } else if let palette = currentPalette {
            codeLabel.font = font
            codeLabel.textColor = palette.ui.fg
            codeLabel.attributedText = nil
            codeLabel.text = currentCode
        } else {
            codeLabel.attributedText = nil
            codeLabel.text = currentCode
        }
    }

    private func copyCodeAndShowFeedback() {
        UIPasteboard.general.string = currentCode
        AppHaptics.impact(style: .light, intensity: 0.7)

        copyButton.configuration?.image = UIImage(systemName: "checkmark")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            self.copyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
        }
    }

    private func updateMeasuredCodeWidth(_ text: NSAttributedString) {
        measuredUnwrappedCodeWidth = max(1, ceil(Self.widestLineWidth(text)))
        applyCurrentLineWrapping(resetHorizontalOffset: false)
    }

    private func applyCurrentLineWrapping(resetHorizontalOffset: Bool) {
        codeLabel.textContainer.lineBreakMode = isLineWrappingEnabled ? .byCharWrapping : .byClipping
        codeScrollView.isScrollEnabled = !isLineWrappingEnabled
        codeScrollView.alwaysBounceHorizontal = false
        codeScrollView.showsHorizontalScrollIndicator = false
        if isLineWrappingEnabled {
            codeLabelWidthConstraint?.isActive = false
            wrappedLabelWidthConstraint?.isActive = true
        } else {
            wrappedLabelWidthConstraint?.isActive = false
            codeLabelWidthConstraint?.constant = measuredUnwrappedCodeWidth
            codeLabelWidthConstraint?.isActive = true
        }
        updateTextContainerForCurrentWrapping()

        if resetHorizontalOffset {
            codeScrollView.setContentOffset(.zero, animated: false)
        }

        codeLabel.invalidateIntrinsicContentSize()
        codeScrollView.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        superview?.setNeedsLayout()
    }

    /// Wrapped, the container tracks the label's width once laid out; `width`
    /// is the wrap width until then (a measurement at a target width).
    private func updateTextContainerForCurrentWrapping(width: CGFloat? = nil) {
        codeLabel.textContainer.widthTracksTextView = isLineWrappingEnabled
        let laidOutWidth = codeLabel.bounds.width > 0 ? codeLabel.bounds.width : nil
        codeLabel.textContainer.size = isLineWrappingEnabled
            ? CGSize(
                width: max(1, width ?? laidOutWidth ?? wrappedCodeWidth()),
                height: CGFloat.greatestFiniteMagnitude
            )
            : CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        codeLabel.layoutManager.invalidateLayout(
            forCharacterRange: NSRange(location: 0, length: codeLabel.textStorage.length),
            actualCharacterRange: nil
        )
        codeLabel.layoutManager.ensureLayout(for: codeLabel.textContainer)
    }

    private func wrappedCodeWidth(availableWidth explicitAvailableWidth: CGFloat? = nil) -> CGFloat {
        let availableWidth = explicitAvailableWidth
            ?? [codeScrollView.bounds.width, bounds.width, superview?.bounds.width ?? 0]
                .first(where: { $0 > Self.codeHorizontalPadding })
            ?? 320
        return max(1, availableWidth - Self.codeHorizontalPadding)
    }

    private func updateWrapButton() {
        let palette = currentPalette ?? ThemeRuntimeState.currentPalette()
        var config = wrapButton.configuration ?? .plain()
        config.title = nil
        config.image = UIImage(systemName: CodeWrapControl.symbolName)
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: 12, weight: .regular
        )
        config.baseForegroundColor = isLineWrappingEnabled ? palette.ui.blue : palette.ui.fgDim
        config.background.backgroundColor = isLineWrappingEnabled
            ? palette.ui.blue.withAlphaComponent(0.14)
            : .clear
        config.background.cornerRadius = 8
        wrapButton.configuration = config
        wrapButton.accessibilityLabel = isLineWrappingEnabled ? "Unwrap code lines" : "Wrap code lines"
        wrapButton.accessibilityValue = isLineWrappingEnabled ? "On" : "Off"
    }

    private func invalidateTimelineLayout() {
        ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    private func showCopiedFlash() {
        showCopiedOverlay(on: self)
    }
}

#if DEBUG
struct NativeCodeBlockLayoutDiagnostics {
    let wrapsLines: Bool
    let headerTopInset: CGFloat
    let headerHeight: CGFloat
    let codeTopInset: CGFloat
    let headerToCodeGap: CGFloat
}

extension NativeCodeBlockView {
    var debugHasHighlightedTextForTesting: Bool { highlightedText != nil }

    func debugCancelHighlightTaskForTesting() {
        highlightTask?.cancel()
        highlightTask = nil
    }

    var debugWrapButtonAccessibilityLabelForTesting: String? {
        wrapButton.accessibilityLabel
    }

    var debugWrapButtonAccessibilityValueForTesting: String? {
        wrapButton.accessibilityValue
    }

    func layoutDiagnosticsForTesting() -> NativeCodeBlockLayoutDiagnostics {
        layoutIfNeeded()
        let headerFrame = headerStack.convert(headerStack.bounds, to: self)
        let codeFrame = codeScrollView.convert(codeScrollView.bounds, to: self)
        return NativeCodeBlockLayoutDiagnostics(
            wrapsLines: isLineWrappingEnabled,
            headerTopInset: headerFrame.minY,
            headerHeight: headerFrame.height,
            codeTopInset: codeFrame.minY,
            headerToCodeGap: codeFrame.minY - headerFrame.maxY
        )
    }
}
#endif

extension NativeCodeBlockView: UITextViewDelegate {
    /// The architecture guard (`timeline-text-link-interception`,
    /// `dev/architecture-client.md`) requires every timeline text view to answer a link tap
    /// through Oppi rather than UIKit's default, even code, which draws no links of its own.
    func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        guard case let .link(url) = textItem.content else { return defaultAction }
        guard let request = MarkdownLinkInteractionSupport.contextFreeRequest(for: url) else { return defaultAction }
        return MarkdownLinkInteractionSupport.primaryAction(
            for: request,
            from: textView,
            defaultAction: defaultAction
        )
    }

    func textView(
        _ textView: UITextView,
        editMenuForTextIn range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        ReviewCommentSelectionEditMenuSupport.buildMenu(
            textView: textView,
            range: range,
            suggestedActions: suggestedActions,
            router: reviewCommentSelectionRouter,
            sourceContext: reviewCommentSourceContext
        )
    }
}
