import UIKit

/// Expanded generic tool call, painted as a notebook cell rather than a
/// markdown note with fenced blocks.
///
/// The source (code, or the call's arguments) sits in an inset card. Nested calls and the result hang off a
/// rail underneath, the way a notebook attaches outputs to its cell. The row
/// header already shows status, glyph, duration, call count, and language, so
/// the cell repeats none of them. The view does not know tool names;
/// `NotebookCellPlan` already decided.
///
/// Inline, the cell is a preview: text is not selectable, so a double-tap
/// reaches the row and opens the reader, and long sections are trimmed so the
/// calls and output stay visible. The reader shows everything, selectable,
/// with review comments, and follows the code family's Viewing Options: text
/// scale for every label, and Wrap Text for the code and printed output.
///
/// This view does not scroll. The timeline owns vertical pans. The reader
/// wraps the cell in its own scroll view.
@MainActor
final class NotebookCellView: UIView {
    enum Mode {
        case inline
        case reader(ReaderSelection)
    }

    /// Review-comment sources for the reader. Nil contexts still select and copy.
    struct ReaderSelection {
        var router: ReviewCommentSelectionRouter?
        var code: ReviewCommentSourceContext?
        var output: ReviewCommentSourceContext?
        var markdown: ReviewCommentSourceContext?
    }

    /// Inline preview budgets. The row viewport caps the cell at 620 pt;
    /// trimming keeps a long script from hiding its calls and output.
    private enum InlineLimit {
        static let codeLines = 12
        static let codeCharacters = 2_400
        /// A script's calls are what it did; its source yields room to them.
        /// The character budget also bounds lines that wrap on a phone.
        static let codeLinesWithCalls = 6
        static let codeCharactersWithCalls = 480
        static let calls = 6
        static let outputLines = 10
        static let outputCharacters = 1_600
        /// Formatted documents are larger than stdout, but the row still
        /// clips at 620 pt. Parsing the whole document on the tap, then
        /// throwing the layout away, is the multi-second expansion.
        static let richLines = 40
        static let richCharacters = 6_000
    }

    private let mode: Mode
    private let contentStack = UIStackView()
    private let card = UIView()
    private let accent = UIView()
    private let cardStack = UIStackView()
    private let attachments = UIView()
    private let rail = UIView()
    private let attachmentStack = UIStackView()
    private let fadeMask = CAGradientLayer()
    private var appliedPlan: NotebookCellPlan?
    private var appliedTheme: ThemeID?
    private var appliedPressure = StreamingRenderPolicy.ResourcePressure.nominal
    /// Reader only. Inline cells keep the timeline's tool type and wrap.
    private var readerPreferences = FullScreenReaderContentFamily.code.defaultPreferences
    private var highlightTask: Task<Void, Never>?
    private var highlightGeneration = 0
    private var nextHighlightToken = 0
    /// The source views on screen and what they were built for. While only the
    /// source text or its colours change they stay, and the text grows in them.
    private var sourceRows: [SourceRow] = []
    private var sourceLayout: SourceLayout?
    private var fittedHeightByWidth: [Int: CGFloat] = [:]
    private var fittedWidthBucket: Int?
    private(set) lazy var textLinkDelegate = TimelineTextLinkDelegate(
        classifyLink: { url in
            MarkdownLinkInteractionSupport.contextFreeRequest(for: url)
        },
        offersLinkMenu: false,
        editMenu: { [weak self] textView, range, suggestedActions in
            guard let self else { return nil }
            guard let selection = self.readerSelection else { return nil }
            let context = textView.accessibilityIdentifier == "tool.notebook.code" ? selection.code : selection.output
            return ReviewCommentSelectionEditMenuSupport.buildMenu(
                textView: textView,
                range: range,
                suggestedActions: suggestedActions,
                router: selection.router,
                sourceContext: context
            )
        }
    )

    /// Width the host lays this cell out at, when it knows before layout (a
    /// timeline row configured in a new cell). Formatted output's diagrams
    /// lay out at their share of it before the cell is first measured.
    var hostLayoutWidth: CGFloat? {
        didSet {
            guard hostLayoutWidth != oldValue else { return }
            fittedHeightByWidth.removeAll()
            for view in markdownViews(in: attachmentStack) {
                view.hostLayoutWidth = richOutputWidth
            }
        }
    }

    /// Outputs sit right of the rail: its offset, its width, the gap after
    /// it, and the trailing inset.
    private enum AttachmentInset {
        static let railLeading: CGFloat = 0.5
        static let railWidth: CGFloat = 2
        static let gap: CGFloat = 11
        static let trailing: CGFloat = 2
        static let horizontal = railLeading + railWidth + gap + trailing
    }

    private var richOutputWidth: CGFloat? {
        guard let hostLayoutWidth else { return nil }
        let width = hostLayoutWidth - AttachmentInset.horizontal
        return width > 0 ? width : nil
    }

    #if DEBUG
    nonisolated(unsafe) static var deferredHighlightDelayForTesting: Duration?
    private(set) var debugDeferredHighlightCountForTesting = 0
    var debugHighlightPendingForTesting: Bool { highlightTask != nil }
    #endif

    init(mode: Mode = .inline) {
        self.mode = mode
        super.init(frame: .zero)
        accessibilityIdentifier = "tool.notebook.cell"
        build()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: Self, previous: UITraitCollection) in
            guard previous.preferredContentSizeCategory
                != view.traitCollection.preferredContentSizeCategory else { return }
            view.fittedHeightByWidth.removeAll()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        highlightTask?.cancel()
    }

    private var isReader: Bool {
        if case .reader = mode { return true }
        return false
    }

    private var readerSelection: ReaderSelection? {
        if case .reader(let selection) = mode { return selection }
        return nil
    }

    /// Reader only: repaints with the new text scale and wrapping.
    func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        guard isReader, preferences != readerPreferences else { return }
        readerPreferences = preferences
        guard let plan = appliedPlan else { return }
        fittedHeightByWidth.removeAll()
        paint(plan, theme: appliedTheme ?? ThemeRuntimeState.currentThemeID(), sourceChanged: true)
        invalidateIntrinsicContentSize()
    }

    /// Returns whether the painted plan changed and the row should remeasure.
    @discardableResult
    func apply(
        _ plan: NotebookCellPlan,
        pressure: StreamingRenderPolicy.ResourcePressure = .nominal
    ) -> Bool {
        let theme = ThemeRuntimeState.currentThemeID()
        guard plan != appliedPlan || theme != appliedTheme || pressure != appliedPressure else { return false }
        // The first call shrinks the inline source budget.
        let sourceChanged = plan.sources != appliedPlan?.sources
            || plan.calls.isEmpty != (appliedPlan?.calls.isEmpty ?? true)
            || plan.isWritingInput != appliedPlan?.isWritingInput
            || plan.metadata != appliedPlan?.metadata
            || theme != appliedTheme
        appliedPlan = plan
        appliedTheme = theme
        appliedPressure = pressure
        fittedHeightByWidth.removeAll()
        let startNs = ChatTimelinePerf.timestampNs()
        paint(plan, theme: theme, sourceChanged: sourceChanged)
        let outputBytes: Int = switch plan.output {
        case .none: 0
        case .stdout(let text), .rich(let text): text.utf8.count
        }
        ChatTimelinePerf.recordRenderStrategy(
            mode: "notebook.paint",
            durationMs: ChatTimelinePerf.elapsedMs(since: startNs),
            inputBytes: plan.sources.reduce(0) { $0 + $1.code.utf8.count } + outputBytes
        )
        return true
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let width = targetSize.width > 1 ? targetSize.width : max(1, bounds.width)
        let bucket = Int(width.rounded())
        // Expansion measures this cell from the row, the host, and the
        // collection. TextKit does not need to run on every one of those.
        // A rich body sizes from its own bounds and reports a 320 pt height
        // until laid out, so that first pass must not stick.
        let deferCache = hasUnsizedRichOutput
        if !deferCache, let cached = fittedHeightByWidth[bucket] {
            return CGSize(width: width, height: cached)
        }
        let fitted = contentStack.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        let height = max(48, ceil(fitted.height))
        if !deferCache {
            fittedHeightByWidth[bucket] = height
        }
        return CGSize(width: width, height: height)
    }

    /// Rich output uses `intrinsicContentSize` at 320 pt while its bounds
    /// width is still 0. Caching that pass freezes the wrong row height.
    private var hasUnsizedRichOutput: Bool {
        guard case .rich = appliedPlan?.output else { return false }
        return markdownViews(in: self).contains { $0.bounds.width < 1 }
    }

    private func markdownViews(in root: UIView) -> [AssistantMarkdownContentView] {
        var found: [AssistantMarkdownContentView] = (root as? AssistantMarkdownContentView).map { [$0] } ?? []
        for subview in root.subviews {
            found.append(contentsOf: markdownViews(in: subview))
        }
        return found
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateFade()
        let bucket = Int(bounds.width.rounded())
        if bounds.width > 1, fittedWidthBucket != bucket {
            fittedWidthBucket = bucket
            fittedHeightByWidth.removeAll()
        }
    }

    // MARK: - Build

    private func build() {
        clipsToBounds = true
        contentStack.axis = .vertical
        contentStack.spacing = 10
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentStack)

        card.layer.cornerRadius = 10
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1
        card.clipsToBounds = true
        accent.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(accent)

        cardStack.axis = .vertical
        cardStack.spacing = 6
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cardStack)

        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.layer.cornerRadius = 1
        attachments.addSubview(rail)
        attachmentStack.axis = .vertical
        attachmentStack.spacing = 12
        attachmentStack.translatesAutoresizingMaskIntoConstraints = false
        attachments.addSubview(attachmentStack)

        contentStack.addArrangedSubview(card)
        contentStack.addArrangedSubview(attachments)

        fadeMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]

        // The content never stretches and never squeezes. Taller than its
        // content, the cell leaves space below (the equality sits under label
        // hugging). Shorter, as in a capped timeline row, the cap breaks below
        // label compression resistance (750) and the cell clips. Unconstrained,
        // including the reader, the equality holds and the cell fits its content.
        let bottom = contentStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = .fittingSizeLevel
        let cap = contentStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor)
        cap.priority = UILayoutPriority(749)
        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: topAnchor),
            bottom,
            cap,
            accent.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            accent.topAnchor.constraint(equalTo: card.topAnchor),
            accent.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            accent.widthAnchor.constraint(equalToConstant: 3),
            cardStack.leadingAnchor.constraint(equalTo: accent.trailingAnchor, constant: 10),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            cardStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            // The rail continues the card's accent edge down through the outputs.
            rail.leadingAnchor.constraint(equalTo: attachments.leadingAnchor, constant: AttachmentInset.railLeading),
            rail.widthAnchor.constraint(equalToConstant: AttachmentInset.railWidth),
            rail.topAnchor.constraint(equalTo: attachments.topAnchor),
            rail.bottomAnchor.constraint(equalTo: attachments.bottomAnchor),
            attachmentStack.leadingAnchor.constraint(equalTo: rail.trailingAnchor, constant: AttachmentInset.gap),
            attachmentStack.trailingAnchor.constraint(equalTo: attachments.trailingAnchor, constant: -AttachmentInset.trailing),
            attachmentStack.topAnchor.constraint(equalTo: attachments.topAnchor, constant: 2),
            attachmentStack.bottomAnchor.constraint(equalTo: attachments.bottomAnchor, constant: -2),
        ])
    }

    // MARK: - Paint

    private func paint(_ plan: NotebookCellPlan, theme: ThemeID, sourceChanged: Bool) {
        let palette = theme.palette
        card.backgroundColor = palette.ui.bgDark
        card.layer.borderColor = palette.ui.mdCodeBlockBorder.cgColor
        accent.backgroundColor = plan.failed ? palette.red : palette.blue
        rail.backgroundColor = (plan.failed ? palette.ui.red : palette.ui.comment).withAlphaComponent(0.3)
        let kind = plan.inputIsCode ? "Code cell" : "Tool call"
        accessibilityLabel = plan.running ? "\(kind), running" : (plan.failed ? "\(kind), failed" : kind)
        card.isHidden = plan.sources.isEmpty && plan.metadata.isEmpty

        if sourceChanged || cardStack.arrangedSubviews.isEmpty {
            cancelDeferredHighlight()
            paintSource(plan, palette: palette, theme: theme)
        }
        rebuildAttachments(plan, palette: palette, theme: theme)
        setNeedsLayout()
    }

    private struct SourceRow {
        let text: UITextView
        let more: UILabel?
    }

    /// Everything about the source card but its text.
    private struct SourceLayout: Equatable {
        let labels: [String?]
        let trimmed: [Bool]
        let metadata: [String]
        let theme: ThemeID
        let preferences: FullScreenReaderPreferences
    }

    private func paintSource(_ plan: NotebookCellPlan, palette: ThemePalette, theme: ThemeID) {
        let shown = plan.sources.map { shownSource($0, hasCalls: !plan.calls.isEmpty) }
        let layout = SourceLayout(
            labels: plan.sources.map(\.label),
            trimmed: shown.map { $0.hiddenLines > 0 },
            metadata: plan.metadata,
            theme: theme,
            preferences: readerPreferences
        )
        if layout != sourceLayout {
            sourceLayout = layout
            rebuildSourceRows(layout, palette: palette)
        }
        var deferredHighlights: [NotebookDeferredHighlight] = []
        for (row, (source, shown)) in zip(sourceRows, zip(plan.sources, shown)) {
            if let deferred = paintCode(
                shown.text, language: source.syntaxLanguage, isStreaming: plan.isWritingInput,
                into: row.text, palette: palette, theme: theme
            ) {
                deferredHighlights.append(deferred)
            }
            row.more?.text = Self.moreText(lines: shown.hiddenLines)
            (row.text.superview as? NotebookUnwrappedTextScroller)?.fitText()
        }
        scheduleDeferredHighlights(deferredHighlights)
    }

    private func shownSource(_ source: NotebookCellPlan.Source, hasCalls: Bool) -> Trimmed {
        // Leading lines stay so review-comment line numbers match the source.
        var code = Substring(source.code)
        while code.last?.isNewline == true { code = code.dropLast() }
        if isReader { return Trimmed(text: String(code), hiddenLines: 0) }
        return hasCalls
            ? Trimmed(String(code), lines: InlineLimit.codeLinesWithCalls, characters: InlineLimit.codeCharactersWithCalls)
            : Trimmed(String(code), lines: InlineLimit.codeLines, characters: InlineLimit.codeCharacters)
    }

    private func rebuildSourceRows(_ layout: SourceLayout, palette: ThemePalette) {
        cardStack.arrangedSubviews.forEach {
            cardStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        sourceRows = zip(layout.labels, layout.trimmed).map { label, trimmed in
            if let label {
                cardStack.addArrangedSubview(sectionCaption(label, color: palette.ui.comment))
            }
            let view = textView()
            view.accessibilityIdentifier = "tool.notebook.code"
            cardStack.addArrangedSubview(lineLayout(view))
            let more = trimmed ? caption("", color: palette.ui.comment) : nil
            if let more { cardStack.addArrangedSubview(more) }
            return SourceRow(text: view, more: more)
        }
        if !layout.metadata.isEmpty {
            let meta = UILabel()
            meta.font = scaled(AppFont.monoSmall)
            meta.textColor = palette.ui.fgDim
            meta.numberOfLines = isReader ? 0 : 2
            meta.text = layout.metadata.joined(separator: "\n")
            cardStack.setCustomSpacing(10, after: cardStack.arrangedSubviews.last ?? meta)
            cardStack.addArrangedSubview(meta)
        }
    }

    /// Paints plain text immediately. Returns a highlight to run after the
    /// tap when the code row's own policy would not color this on the main
    /// thread. A long shell argument, the usual notebook source, is one line
    /// well past that threshold.
    private func paintCode(
        _ code: String,
        language: SyntaxLanguage,
        isStreaming: Bool,
        into view: UITextView,
        palette: ThemePalette,
        theme: ThemeID
    ) -> NotebookDeferredHighlight? {
        let font = codeFont
        view.tag = 0
        let tier = StreamingRenderPolicy.tier(
            forCode: code,
            language: ToolRowCodeRenderStrategy.languageCategory(for: language),
            isStreaming: isStreaming,
            pressure: appliedPressure
        )
        guard tier != .cheap, shouldHighlight(code) else {
            view.showPlainCode(code, font: font, color: palette.ui.fg)
            return nil
        }
        let signature = Self.highlightSignature(code: code, language: language, theme: theme, font: font)
        if let cached = ToolRowRenderCache.get(signature: signature) {
            view.showHighlightedCode(cached)
            return nil
        }
        if tier == .full {
            let colored = highlighted(code, language: language, theme: theme, font: font)
            ToolRowRenderCache.set(signature: signature, attributed: colored)
            view.showHighlightedCode(colored)
            return nil
        }
        view.showPlainCode(code, font: font, color: palette.ui.fg)
        nextHighlightToken += 1
        view.tag = nextHighlightToken
        return NotebookDeferredHighlight(
            token: nextHighlightToken, code: code, language: language, theme: theme, signature: signature
        )
    }

    private func highlighted(
        _ code: String,
        language: SyntaxLanguage,
        theme: ThemeID,
        font: UIFont
    ) -> NSAttributedString {
        let highlighted = NSMutableAttributedString(
            attributedString: SyntaxHighlighter.highlight(code, language: language, themeID: theme)
        )
        highlighted.addAttribute(
            .font, value: font, range: NSRange(location: 0, length: highlighted.length)
        )
        return highlighted
    }

    private func scheduleDeferredHighlights(_ snippets: [NotebookDeferredHighlight]) {
        cancelDeferredHighlight()
        guard !snippets.isEmpty else { return }
        highlightGeneration += 1
        let generation = highlightGeneration
        let expectedTokens = Set(snippets.map(\.token))
        highlightTask = Task.detached(priority: .utility) { [weak self] in
            #if DEBUG
            if let delay = Self.deferredHighlightDelayForTesting {
                try? await Task.sleep(for: delay)
            }
            #endif
            guard !Task.isCancelled else { return }
            let start = ContinuousClock.now
            let painted = snippets.map { snippet in
                NotebookDeferredHighlightResult(
                    token: snippet.token,
                    colored: SyntaxHighlighter.highlight(
                        snippet.code, language: snippet.language, themeID: snippet.theme
                    ),
                    signature: snippet.signature
                )
            }
            let durationMs = Int((ContinuousClock.now - start) / .milliseconds(1))
            let inputBytes = snippets.reduce(0) { $0 + $1.code.utf8.count }
            await MainActor.run { [weak self] in
                guard let self, self.highlightGeneration == generation else { return }
                let font = self.codeFont
                for result in painted {
                    let withFont = NSMutableAttributedString(attributedString: result.colored)
                    withFont.addAttribute(
                        .font, value: font, range: NSRange(location: 0, length: withFont.length)
                    )
                    ToolRowRenderCache.set(signature: result.signature, attributed: withFont)
                    self.installDeferredHighlight(withFont, token: result.token, expectedTokens: expectedTokens)
                }
                ChatTimelinePerf.recordRenderStrategy(
                    mode: "notebook.deferred.highlight",
                    durationMs: durationMs,
                    inputBytes: inputBytes,
                    language: snippets.first?.language.displayName
                )
                #if DEBUG
                self.debugDeferredHighlightCountForTesting += 1
                #endif
                if self.highlightGeneration == generation {
                    self.highlightTask = nil
                }
            }
        }
    }

    private func installDeferredHighlight(
        _ colored: NSAttributedString,
        token: Int,
        expectedTokens: Set<Int>
    ) {
        guard expectedTokens.contains(token) else { return }
        for view in textViews(in: cardStack) where view.tag == token {
            view.showHighlightedCode(colored)
        }
    }

    private func cancelDeferredHighlight() {
        // Bump so an in-flight task cannot install onto the next paint.
        highlightGeneration += 1
        highlightTask?.cancel()
        highlightTask = nil
    }

    private func textViews(in root: UIView) -> [UITextView] {
        var found: [UITextView] = (root as? UITextView).map { [$0] } ?? []
        for subview in root.subviews {
            found.append(contentsOf: textViews(in: subview))
        }
        return found
    }

    /// The cached highlight carries its font, so the reader's text scale is
    /// part of the key.
    private static func highlightSignature(
        code: String,
        language: SyntaxLanguage,
        theme: ThemeID,
        font: UIFont
    ) -> Int {
        var hasher = Hasher()
        hasher.combine("notebook")
        hasher.combine(code)
        hasher.combine(language)
        hasher.combine(theme)
        hasher.combine(font.fontName)
        hasher.combine(font.pointSize)
        return hasher.finalize()
    }

    private func shouldHighlight(_ code: String) -> Bool {
        code.utf8.count <= 16 * 1024 && code.split(separator: "\n", omittingEmptySubsequences: false).count <= 400
    }

    private func rebuildAttachments(_ plan: NotebookCellPlan, palette: ThemePalette, theme: ThemeID) {
        attachmentStack.arrangedSubviews.forEach {
            attachmentStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        attachments.isHidden = !plan.hasOutputWell

        if !plan.calls.isEmpty || plan.omittedCalls > 0 || plan.callsIncomplete {
            attachmentStack.addArrangedSubview(callsSection(plan, palette: palette))
        }
        if let output = outputSection(plan, palette: palette, theme: theme) {
            attachmentStack.addArrangedSubview(output)
        } else if plan.running && plan.calls.isEmpty {
            attachmentStack.addArrangedSubview(caption("Running…", color: palette.ui.fgDim))
        }
        if let note = plan.availabilityNote {
            attachmentStack.addArrangedSubview(caption(note, color: palette.ui.comment))
        }
    }

    private func callsSection(_ plan: NotebookCellPlan, palette: ThemePalette) -> UIView {
        let section = sectionStack()
        section.addArrangedSubview(sectionCaption("CALLS", color: palette.ui.comment))
        let shown = isReader ? plan.calls : plan.inlineCalls(limit: InlineLimit.calls)
        for call in shown {
            section.addArrangedSubview(callRow(call, palette: palette))
        }
        let hidden = plan.calls.count - shown.count + plan.omittedCalls
        if hidden > 0 {
            section.addArrangedSubview(caption("+\(hidden) more \(hidden == 1 ? "call" : "calls")", color: palette.ui.fgDim))
        }
        if plan.callsIncomplete {
            section.addArrangedSubview(caption(NestedToolCalls.incompleteNote, color: palette.ui.fgDim))
        }
        return section
    }

    private func outputSection(_ plan: NotebookCellPlan, palette: ThemePalette, theme: ThemeID) -> UIView? {
        let body: UIView
        var hiddenLines = 0
        switch plan.output {
        case .none:
            return nil
        case .stdout(let text):
            let shown = isReader
                ? Trimmed(text: text, hiddenLines: 0)
                : Trimmed(text, lines: InlineLimit.outputLines, characters: InlineLimit.outputCharacters)
            hiddenLines = shown.hiddenLines
            let view = textView()
            view.accessibilityIdentifier = "tool.notebook.output"
            view.font = codeFont
            view.textColor = palette.ui.toolOutput
            view.text = shown.text
            body = lineLayout(view)
        case .rich(let markdown):
            // The reader keeps the formatted document. Inline, a long JSON
            // result was parsed and laid out in full, then the 620 pt cap
            // threw that layout away. The row already fades a clipped cell;
            // a caption after this body would sit past that cap.
            let shown = isReader
                ? Trimmed(text: markdown, hiddenLines: 0)
                : Trimmed(markdown, lines: InlineLimit.richLines, characters: InlineLimit.richCharacters)
            let view = AssistantMarkdownContentView()
            view.accessibilityIdentifier = "tool.notebook.output"
            view.hostLayoutWidth = richOutputWidth
            view.apply(configuration: .make(
                content: shown.text,
                isStreaming: plan.running,
                themeID: theme,
                textSelectionEnabled: isReader,
                reviewCommentSelectionRouter: readerSelection?.router,
                reviewCommentSourceContext: readerSelection?.markdown,
                readerPreferences: isReader ? readerPreferences : nil
            ))
            body = view
        }
        let section = sectionStack()
        section.addArrangedSubview(sectionCaption(
            plan.failed ? "OUTPUT · ERROR" : "OUTPUT",
            color: plan.failed ? palette.ui.red : palette.ui.comment
        ))
        section.addArrangedSubview(body)
        if hiddenLines > 0 {
            section.addArrangedSubview(caption(Self.moreText(lines: hiddenLines), color: palette.ui.comment))
        }
        return section
    }

    private func callRow(_ call: NotebookCellPlan.Call, palette: ThemePalette) -> UIView {
        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .top
        row.spacing = 6
        row.accessibilityIdentifier = "tool.notebook.call"

        let lineHeight = codeFont.lineHeight
        // One leading slot for every row, so names line up whatever leads them: the tool's icon,
        // tinted by status, else the working mark or the status symbol. An icon row shows a running
        // or unsuccessful outcome beside its elapsed time too, so it never rests on colour alone.
        let glyph: UIView
        var trailingMark: UIView?
        if let toolImage = call.icon.map({
            UIImage.chatIcon(.symbol($0), UIImage.SymbolConfiguration(font: codeFont, scale: .medium)
                .applying(UIImage.SymbolConfiguration(weight: .semibold)))
        }) {
            let image = UIImageView(image: toolImage)
            image.tintColor = statusColor(call.status, palette: palette)
            glyph = image
            switch call.status {
            case "ok": break
            case "running": trailingMark = workingMark(palette: palette)
            default: trailingMark = statusMark(call.status, palette: palette)
            }
        } else if call.status == "running" {
            glyph = workingMark(palette: palette)
        } else {
            glyph = statusMark(call.status, palette: palette)
        }
        let icon = UIView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        glyph.translatesAutoresizingMaskIntoConstraints = false
        icon.addSubview(glyph)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: ceil(lineHeight * 1.15)),
            icon.heightAnchor.constraint(equalToConstant: lineHeight),
            glyph.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
        ])
        if glyph is WorkingMarkView {
            // Caption type outgrows the code line at accessibility sizes; the mark stays in its slot.
            NSLayoutConstraint.activate([
                glyph.widthAnchor.constraint(lessThanOrEqualTo: icon.widthAnchor),
                glyph.heightAnchor.constraint(lessThanOrEqualTo: icon.heightAnchor),
            ])
        }
        if let trailingMark {
            // Centred on the first code line, like the leading glyph.
            trailingMark.translatesAutoresizingMaskIntoConstraints = false
            trailingMark.heightAnchor.constraint(equalToConstant: lineHeight).isActive = true
            trailingMark.setContentHuggingPriority(.required, for: .horizontal)
        }

        // Name and subject share one label so they wrap together in the
        // reader and truncate together inline. Without a subject the
        // arguments stand in for it; with one, only the reader adds them.
        let text = NSMutableAttributedString(string: call.name, attributes: [
            .font: scaled(AppFont.monoMediumSemibold),
            .foregroundColor: palette.ui.fg,
        ])
        if let detail = call.subject ?? call.arguments {
            text.append(NSAttributedString(string: "  " + detail, attributes: [
                .font: codeFont,
                .foregroundColor: call.subject == nil ? palette.ui.fgDim : palette.ui.fg,
            ]))
        }
        let label = UILabel()
        label.attributedText = text
        label.numberOfLines = isReader ? 0 : 1
        label.lineBreakMode = isReader ? .byWordWrapping : .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let column = UIStackView(arrangedSubviews: [label])
        column.axis = .vertical
        column.spacing = 2
        if isReader, call.subject != nil, let arguments = call.arguments {
            let argumentsLabel = UILabel()
            argumentsLabel.font = codeFont
            argumentsLabel.textColor = palette.ui.fgDim
            argumentsLabel.numberOfLines = 0
            argumentsLabel.lineBreakMode = .byWordWrapping
            argumentsLabel.text = arguments
            column.addArrangedSubview(argumentsLabel)
        }
        if let error = call.error {
            let errorLabel = UILabel()
            errorLabel.font = scaled(AppFont.monoSmall)
            errorLabel.textColor = palette.ui.red
            errorLabel.numberOfLines = isReader ? 0 : 2
            errorLabel.text = error
            column.addArrangedSubview(errorLabel)
        }
        row.addArrangedSubview(icon)
        row.addArrangedSubview(column)
        if let trailingMark { row.addArrangedSubview(trailingMark) }
        if let duration = call.duration {
            let time = UILabel()
            time.font = scaled(AppFont.monoSmall)
            time.textColor = palette.ui.comment
            time.text = duration
            time.setContentHuggingPriority(.required, for: .horizontal)
            time.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(time)
        }
        row.isAccessibilityElement = true
        row.accessibilityLabel = [call.name, call.subject ?? call.arguments, call.status, call.duration, call.error]
            .compactMap { $0 }.joined(separator: ", ")
        return row
    }

    // MARK: - Pieces

    /// Code and printed output. The reader scales it with Viewing Options.
    private var codeFont: UIFont { scaled(AppFont.monoMedium) }

    private func scaled(_ font: UIFont) -> UIFont {
        isReader ? FullScreenCodeTypography.scaledFont(font, scale: readerPreferences.textScale) : font
    }

    /// Unwrapped reader text scrolls sideways in its own block, so the calls
    /// and formatted output beside it stay at the readable width.
    private func lineLayout(_ view: UITextView) -> UIView {
        guard isReader, !readerPreferences.wrapsText else { return view }
        return NotebookUnwrappedTextScroller(view)
    }

    private func textView() -> UITextView {
        // A plain selectable text view still begins its pan when scrolling is
        // off and blocks the timeline. BaselineSafeTextView refuses that pan.
        let view = BaselineSafeTextView()
        view.isEditable = false
        // Inline text must not select: a double-tap belongs to the row and
        // opens the reader. The reader selects and comments.
        view.isSelectable = isReader
        view.delegate = isReader ? textLinkDelegate : nil
        view.isScrollEnabled = false
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.lineBreakMode = .byCharWrapping
        view.textContainer.widthTracksTextView = true
        view.font = codeFont
        // Match the cell cap (749 beats nothing at 750). Required resistance
        // fought the row's required viewport height on every expansion measure.
        view.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        view.setContentHuggingPriority(.required, for: .vertical)
        return view
    }

    private func sectionStack() -> UIStackView {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 6
        return stack
    }

    private func sectionCaption(_ text: String, color: UIColor) -> UILabel {
        let label = UILabel()
        label.attributedText = NSAttributedString(string: text, attributes: [
            .font: scaled(AppFont.monoSmallSemibold),
            .foregroundColor: color,
            .kern: 1.2,
        ])
        label.accessibilityTraits = .header
        return label
    }

    private static func moreText(lines: Int) -> String {
        "+\(lines) more \(lines == 1 ? "line" : "lines")"
    }

    private func caption(_ text: String, color: UIColor) -> UILabel {
        let label = UILabel()
        label.font = scaled(AppFont.monoSmall)
        label.textColor = color
        label.numberOfLines = 0
        label.text = text
        return label
    }

    /// The chat's spinning working mark; it sizes itself to caption type, but gives way to the
    /// first code line's height and the leading slot, scaling to fit.
    private func workingMark(palette: ThemePalette) -> UIView {
        let mark = WorkingMarkView(textStyle: .caption2, inChat: true)
        mark.apply(palette: palette)
        mark.isAccessibilityElement = false
        mark.contentMode = .scaleAspectFit
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
            mark.setContentHuggingPriority(.defaultHigh, for: axis)
            mark.setContentCompressionResistancePriority(.defaultHigh, for: axis)
        }
        return mark
    }

    private func statusMark(_ status: String, palette: ThemePalette) -> UIView {
        let mark = UIImageView(image: .chatIcon(statusIcon(status), UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)))
        mark.tintColor = statusColor(status, palette: palette)
        mark.contentMode = .center
        return mark
    }

    private func statusIcon(_ status: String) -> IconRole {
        switch status {
        case "ok": return .statusDone
        case "error": return .statusFailed
        default: return .statusSkipped
        }
    }

    private func statusColor(_ status: String, palette: ThemePalette) -> UIColor {
        switch status {
        case "ok": return palette.ui.green
        case "error": return palette.ui.red
        case "running": return palette.ui.blue
        default: return palette.ui.fgDim
        }
    }

    /// Inline, a cell taller than the capped row fades out instead of ending
    /// on a sliced line. The mask is alpha-only, so it suits any background.
    private func updateFade() {
        let clipped = !isReader && contentStack.frame.maxY > bounds.height + 1 && bounds.height > 64
        guard clipped else {
            if layer.mask != nil { layer.mask = nil }
            return
        }
        let fade: CGFloat = 36
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = bounds
        fadeMask.locations = [0, NSNumber(value: Double((bounds.height - fade) / bounds.height)), 1]
        CATransaction.commit()
        if layer.mask !== fadeMask { layer.mask = fadeMask }
    }
}

/// Full-screen notebook reader. The cell does not scroll; this wrapper does,
/// the same shape as the LaTeX body: bounce so a short cell still gets
/// safe-area insets, default inset adjustment.
///
/// A call whose arguments are still streaming opens at the tail and follows
/// it while the reader stays at the bottom, as a streaming file does. A drag
/// away from the bottom stops following; settling back there resumes it.
@MainActor
final class NotebookReaderBody: UIScrollView, ReaderBody, UIScrollViewDelegate {
    private let cell: NotebookCellView
    private var isStreaming: Bool
    private lazy var tailFollow = TailFollowScrollCoordinator(
        scrollView: self,
        shouldAutoFollowTail: isStreaming,
        performLayout: { [weak self] in self?.layoutIfNeeded() }
    )

    init(
        plan: NotebookCellPlan,
        selection: NotebookCellView.ReaderSelection,
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences,
        isStreaming: Bool = false
    ) {
        cell = NotebookCellView(mode: .reader(selection))
        self.isStreaming = isStreaming
        super.init(frame: .zero)
        delegate = self
        alwaysBounceVertical = true
        showsVerticalScrollIndicator = true
        backgroundColor = palette.ui.bg
        accessibilityIdentifier = "fullscreen-notebook.scroll"
        cell.applyReaderPreferences(readerPreferences)
        cell.apply(plan)
        cell.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cell)
        // Readable margins. The width tracks the screen; unwrapped code and
        // output scroll sideways inside the cell.
        let inset: CGFloat = 16
        NSLayoutConstraint.activate([
            cell.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor, constant: inset),
            cell.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor, constant: -inset),
            cell.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor, constant: 12),
            cell.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor, constant: -32),
            cell.widthAnchor.constraint(equalTo: frameLayoutGuide.widthAnchor, constant: -2 * inset),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        cell.applyReaderPreferences(preferences)
    }

    /// The running call's next cell, painted in place. The finished cell
    /// arrives here too and ends following.
    func update(_ plan: NotebookCellPlan, isStreaming: Bool) {
        self.isStreaming = isStreaming
        if !isStreaming {
            tailFollow.shouldAutoFollowTail = false
        }
        guard cell.apply(plan) else { return }
        setNeedsLayout()
        tailFollow.scheduleAutoFollowToBottomIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        tailFollow.onLayoutPass()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        tailFollow.handleWillBeginDragging()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        tailFollow.handleDidScroll(isUserDriven: isDragging || isDecelerating, isStreaming: isStreaming)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        tailFollow.handleDidEndDragging(willDecelerate: decelerate, isStreaming: isStreaming)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        tailFollow.handleDidEndDecelerating(isStreaming: isStreaming)
    }
}

/// One unwrapped reader block. The text view is at least its natural line
/// width, so it never wraps, and at least the block width, so a short block
/// still fills it. Only this block scrolls sideways; vertical pans fall
/// through to the reader.
private final class NotebookUnwrappedTextScroller: UIScrollView {
    private let textView: UITextView
    private let naturalWidth: NSLayoutConstraint

    init(_ textView: UITextView) {
        self.textView = textView
        naturalWidth = textView.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
        super.init(frame: .zero)
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = true
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        accessibilityIdentifier = "tool.notebook.unwrapped"
        textView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textView)

        fitText()
        let fill = textView.widthAnchor.constraint(equalTo: frameLayoutGuide.widthAnchor)
        fill.priority = .defaultLow
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor),
            textView.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor),
            textView.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor),
            textView.widthAnchor.constraint(greaterThanOrEqualTo: frameLayoutGuide.widthAnchor),
            naturalWidth,
            fill,
            frameLayoutGuide.heightAnchor.constraint(equalTo: contentLayoutGuide.heightAnchor),
        ])
    }

    /// Widens the block to its text's longest line. Call after the text changes.
    func fitText() {
        let natural = textView.textStorage.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin],
            context: nil
        )
        // Slack keeps a rounding difference from wrapping the widest line.
        naturalWidth.constant = ceil(natural.width) + 2
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// Leading slice of a long text for the inline preview.
private struct Trimmed {
    var text: String
    var hiddenLines: Int

    init(text: String, hiddenLines: Int) {
        self.text = text
        self.hiddenLines = hiddenLines
    }

    /// Keeps at most `lines` lines and `characters` characters. A line cut
    /// mid-way ends in an ellipsis; whole hidden lines are counted.
    init(_ source: String, lines: Int, characters: Int) {
        let body = source.trimmingCharacters(in: .newlines)
        let all = body.split(separator: "\n", omittingEmptySubsequences: false)
        guard all.count > lines || body.count > characters else {
            self.init(text: body, hiddenLines: 0)
            return
        }
        var kept = all.prefix(lines).joined(separator: "\n")
        var keptLines = min(lines, all.count)
        var cut = false
        if kept.count > characters {
            kept = String(kept.prefix(characters))
            keptLines = kept.split(separator: "\n", omittingEmptySubsequences: false).count
            cut = true
        }
        self.init(text: cut ? kept + "…" : kept, hiddenLines: all.count - keptLines)
    }
}

/// Highlight work that must not run on the expansion tap. Token identifies
/// the text view; a later paint uses a new token so a finished task cannot
/// color a recycled cell.
private struct NotebookDeferredHighlight: Sendable {
    var token: Int
    var code: String
    var language: SyntaxLanguage
    var theme: ThemeID
    var signature: Int
}

private struct NotebookDeferredHighlightResult: @unchecked Sendable {
    var token: Int
    var colored: NSAttributedString
    var signature: Int
}
