import UIKit

/// A book open in the reader: the parsed archive, plus where its reading
/// position lives. `FullScreenCodeContent.book` carries one.
struct EPUBReaderDocument {
    let book: EPUBBook
    /// `EPUBReadingPositionStore.key(serverId:origin:path:)` for this file.
    let positionKey: String
    let filePath: String?
    /// The bar's name for the book (its title, else the file name).
    let title: String
}

/// The reading body for a book: one chapter at a time, as screen-sized pages by
/// default or as one scrolling column when the person asks for it.
///
/// The body owns chapter navigation because the reader's content is a value:
/// a chapter is not a new screen, and its position is restored through
/// `ReaderBody.restoreViewport` from the book's saved block.
///
/// Chrome inside the body: `FullScreenCodeViewController` keeps no per-kind bar
/// answers, so the chapter name, the table of contents, and the appearance
/// control live in a header the body draws. Paged reading floats that header over
/// the page and asks the reader to fade its own controls too, until a tap in the
/// middle of the page brings them back.
@MainActor
final class BookReaderBody: UIView {
    private let document: EPUBReaderDocument
    private let themeID: ThemeID
    private let palette: ThemePalette
    private let selectionRouter: ReviewCommentSelectionRouter?
    private let sourceContext: ReviewCommentSourceContext?
    private let positionStore: EPUBReadingPositionStore
    private let appearanceStore: BookReaderAppearanceStore
    private var appearance: BookReaderAppearance

    private let header = UIView()
    /// The paper the header and the reader's floating bar sit on while the chrome
    /// is shown: a page's text never shows through it.
    private let headerBand = UIView()
    private let headerRule = UIView()
    private let titleLabel = UILabel()
    private let tocButton = UIButton(type: .system)
    private let appearanceButton = UIButton(type: .system)
    private let footer = UIView()
    private let previousButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let progressBar = UIView()
    private let progressLeadingLabel = UILabel()
    private let progressTrailingLabel = UILabel()
    private let placeholder = UILabel()
    private let contentHost = UIView()
    private let pagedView = BookPagedView()
    private lazy var scrollContentConstraints = [
        contentHost.topAnchor.constraint(equalTo: header.bottomAnchor),
        contentHost.bottomAnchor.constraint(equalTo: footer.topAnchor),
        contentHost.leadingAnchor.constraint(equalTo: leadingAnchor),
        contentHost.trailingAnchor.constraint(equalTo: trailingAnchor),
    ]
    /// The header's top, which paged reading pushes below the reader's floating
    /// bar: the bar's items sit in a band the safe area does not reserve, so a
    /// floating header at the safe area's top would put its controls under
    /// them.
    private lazy var headerTop = header.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
    /// The reader's bar items occupy this much height at the top of the content.
    private static let readerBarClearance: CGFloat = 54
    private lazy var pagedContentConstraints = [
        contentHost.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
        contentHost.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor),
        contentHost.leadingAnchor.constraint(equalTo: leadingAnchor),
        contentHost.trailingAnchor.constraint(equalTo: trailingAnchor),
    ]
    /// Height of the "Page 3 of 12" line at the foot of a page.
    static let progressHeight: CGFloat = 26
    /// Where the reading-time estimate comes from: 250 words a minute.
    static let wordsPerMinute: Double = 250
    /// Breathing room between the chapter's last line and the reader's
    /// floating control, which is drawn over this body.
    private static let floatingControlGap: CGFloat = 8
    /// Where the bottom of the "Page 3 of 12" line sits relative to the safe
    /// area: at the very edge for a page, lifted clear of the reader's floating
    /// control for the scrolling footer, which the control would otherwise cover.
    private lazy var progressBottom = progressBar.bottomAnchor.constraint(
        equalTo: safeAreaLayoutGuide.bottomAnchor
    )

    private(set) var chapterIndex: Int
    private var chapterSource: EPUBChapterSource
    private var chapterBody: NativeFullScreenMarkdownBody?
    private var readerPreferences: FullScreenReaderPreferences
    private(set) var mode: BookReadingLayout
    private var style: BookPageStyle
    private var pages: BookChapterPages?
    /// The text area the pages were last laid out at; a change re-paginates.
    private var paginatedTextSize: CGSize = .zero
    /// Set while the stored position is being applied to a freshly built
    /// chapter, so a scroll callback cannot save offset 0 over it.
    private var isRestoringPosition = false
    /// The position to apply once this body has a size. A reader creates the
    /// body before it is laid out, and a page chosen on a zero-height view would
    /// be read as settled.
    private var pendingRestore: EPUBReadingPosition?
    private var scrollObservation: NSKeyValueObservation?
    /// The character the person's position is at: the one a restore put on
    /// screen, or the first character of the page they turned to. It changes
    /// only when the person moves it, so a layout that settles afterwards (a
    /// sheet's final size, a body rebuilt on the way out) cannot walk the saved
    /// position back into an earlier page.
    private var positionCharacter: Int?
    /// The last position this body could name, kept across the moment a layout
    /// switch leaves the new body without a viewport to read: a person who
    /// switches Pages ↔ Scrolling stays where they were, not at the chapter's top.
    private var lastKnownPosition: EPUBReadingPosition?
    /// How many times a scrolling chapter has been asked to open at a stored
    /// block. A chapter's height is only known once it has laid out, so the first
    /// ask can clamp short of the block.
    private var restoreAttempts = 0
    private var scrollProgressPercent = -1
    /// Paged reading starts with the chrome out of the way; the flag keeps the
    /// first layout from hiding it twice.
    private var hasSetUpChromeForMode = false
    private var hasRegisteredTraitChanges = false
    private var isPaginationScheduled = false
    private var isChromeVisible = true
    nonisolated(unsafe) private var backgroundingObserver: NSObjectProtocol?
    nonisolated(unsafe) private var voiceOverObserver: NSObjectProtocol?
    nonisolated(unsafe) private var appearanceObserver: NSObjectProtocol?

    /// The reader fades its own controls while the book is the only thing on
    /// screen. See `ReaderBody.onImmersiveChromeChange`.
    var onImmersiveChromeChange: ((Bool) -> Void)?
    var onContentSurfaceChange: ((ReaderContentSurface?) -> Void)?

    /// A fixed reading paper hands the reader its paper and ink, so the bar and
    /// the floating pills it draws over the page stay legible on it. `original`
    /// is the app's own reader background, which the reader already matches.
    var contentSurface: ReaderContentSurface? {
        guard let colors = appearance.theme.fixedColors else { return nil }
        return ReaderContentSurface(paper: colors.paper, ink: colors.ink)
    }

    var isPaged: Bool { mode == .pages }

    init(
        document: EPUBReaderDocument,
        themeID: ThemeID,
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences,
        reviewCommentSelectionRouter: ReviewCommentSelectionRouter?,
        reviewCommentSourceContext: ReviewCommentSourceContext?,
        positionStore: EPUBReadingPositionStore = EPUBReadingPositionStore(),
        appearanceStore: BookReaderAppearanceStore = .shared
    ) {
        self.document = document
        self.themeID = themeID
        self.palette = palette
        self.readerPreferences = readerPreferences
        self.selectionRouter = reviewCommentSelectionRouter
        self.sourceContext = reviewCommentSourceContext
        self.positionStore = positionStore
        self.appearanceStore = appearanceStore
        self.appearance = appearanceStore.appearance
        self.mode = appearanceStore.appearance.layout
        self.style = BookPageStyle(
            appearance: appearanceStore.appearance,
            palette: palette,
            textScale: readerPreferences.textScale,
            traits: nil
        )

        let saved = positionStore.position(for: document.positionKey)
        let chapter = saved.flatMap { document.book.chapterIndex(forHref: $0.chapterHref) }
            ?? document.book.firstChapterIndex
        self.chapterIndex = chapter
        self.chapterSource = (try? document.book.source(forChapter: chapter)) ?? .unavailable

        super.init(frame: .zero)
        setUpChrome()
        updateContentConstraints()
        installChapterContent()
        restoreStoredPosition(saved)
        observeBackgrounding()
        observeVoiceOverStatus()
        observeAppearanceChanges()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let backgroundingObserver { NotificationCenter.default.removeObserver(backgroundingObserver) }
        if let voiceOverObserver { NotificationCenter.default.removeObserver(voiceOverObserver) }
        if let appearanceObserver { NotificationCenter.default.removeObserver(appearanceObserver) }
    }

    /// A force-quit mid-chapter would rewind to the last chapter change; the
    /// system says it is going away first, which is the last chance to write.
    private func observeBackgrounding() {
        // "queue: .main" so backgrounding posted from any thread runs this
        // body's main-actor work on the main thread instead of trapping.
        backgroundingObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.persistOnBackgrounding() }
        }
    }

    private func persistOnBackgrounding() {
        persistPosition()
    }

    /// A screen reader turned on beside a page needs the chrome the page hid. The
    /// current state is re-resolved against the new status, so the header comes
    /// back rather than leaving the reader with no way out.
    private func observeVoiceOverStatus() {
        voiceOverObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.voiceOverStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.voiceOverStatusDidChange() }
        }
    }

    private func voiceOverStatusDidChange() {
        guard mode == .pages else { return }
        setChromeVisible(isChromeVisible, animated: false)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !hasRegisteredTraitChanges else { return }
        hasRegisteredTraitChanges = true
        // A system text-size change re-flows the pages the way Viewing Options
        // does; the fonts come from the style, so the pages are built again.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.rebuildStyle()
            self.schedulePagination()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        updateChapterContentInset()
        setUpChromeForMode()
        // The reader installs its answer after this body exists, and a chunk can
        // rebuild its controls; the body's own state is the authority, so it says
        // again what the reader should do with its chrome.
        onImmersiveChromeChange?(!isChromeVisible)
        updatePagedGeometry()
        applyPendingRestore()
    }

    /// The chapter's last line keeps a breath above the footer. The footer itself
    /// is lifted clear of the reader's floating control in scrolling, so the line
    /// does not have to reserve that band as well.
    private func updateChapterContentInset() {
        chapterBody?.setBottomContentInset(Self.floatingControlGap)
    }

    /// The band the reader's floating control occupies at the foot of this body:
    /// its padding, its size, and the gap the body keeps above it.
    private static var floatingControlBand: CGFloat {
        FullScreenFloatingControlChrome.bottomPadding
            + FullScreenFloatingControlChrome.controlSize
            + floatingControlGap
    }

    // MARK: - Chrome

    private func setUpChrome() {
        titleLabel.font = .scaled(.headline)
        titleLabel.textColor = palette.ui.fg
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.accessibilityIdentifier = "fullScreen.book.title"

        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "list.bullet")
        tocButton.configuration = configuration
        tocButton.accessibilityIdentifier = "fullScreen.book.toc"
        tocButton.accessibilityLabel = String(localized: "Table of Contents")
        tocButton.addTarget(self, action: #selector(showTableOfContents), for: .touchUpInside)

        var appearanceConfiguration = UIButton.Configuration.plain()
        appearanceConfiguration.image = UIImage(systemName: "textformat.size")
        appearanceButton.configuration = appearanceConfiguration
        appearanceButton.accessibilityIdentifier = "fullScreen.book.aa"
        appearanceButton.accessibilityLabel = String(localized: "Appearance")
        appearanceButton.addTarget(self, action: #selector(presentAppearanceMenu), for: .touchUpInside)

        for (button, title, identifier, symbol) in [
            (previousButton, String(localized: "Previous"), "fullScreen.book.previous", "chevron.backward"),
            (nextButton, String(localized: "Next"), "fullScreen.book.next", "chevron.forward"),
        ] {
            var buttonConfiguration = UIButton.Configuration.plain()
            buttonConfiguration.title = title
            buttonConfiguration.image = UIImage(systemName: symbol)
            buttonConfiguration.imagePlacement = symbol == "chevron.backward" ? .leading : .trailing
            buttonConfiguration.imagePadding = 4
            button.configuration = buttonConfiguration
            button.accessibilityIdentifier = identifier
        }
        previousButton.addTarget(self, action: #selector(previousChapter), for: .touchUpInside)
        nextButton.addTarget(self, action: #selector(nextChapter), for: .touchUpInside)

        placeholder.font = .scaled(.body)
        placeholder.textAlignment = .center
        placeholder.numberOfLines = 0
        placeholder.text = String(localized: "This chapter can't be shown yet")
        placeholder.accessibilityIdentifier = "fullScreen.book.unavailable"
        placeholder.isHidden = true

        progressLeadingLabel.font = .scaled(.footnote)
        progressLeadingLabel.adjustsFontForContentSizeCategory = true
        progressTrailingLabel.font = .scaled(.footnote)
        progressTrailingLabel.adjustsFontForContentSizeCategory = true
        progressTrailingLabel.textAlignment = .right
        // One stop, one sentence: the two ends of the line read as one fact.
        progressBar.isAccessibilityElement = true
        progressBar.accessibilityIdentifier = "fullScreen.book.progress"
        progressBar.accessibilityTraits = .staticText

        pagedView.onPageChange = { [weak self] _ in
            self?.updateProgress()
        }
        pagedView.onUserPageTurn = { [weak self] page in
            guard let self, let pages, pages.pageRanges.indices.contains(page) else { return }
            self.positionCharacter = pages.pageRanges[page].location
        }
        pagedView.onChapterTurn = { [weak self] turn in
            self?.turnChapter(turn)
        }
        pagedView.onChromeToggle = { [weak self] in
            self?.toggleChrome()
        }

        for view in [contentHost, headerBand, header, footer, progressBar, placeholder] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [titleLabel, tocButton, appearanceButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        for view in [previousButton, nextButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(view)
        }
        for view in [progressLeadingLabel, progressTrailingLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            progressBar.addSubview(view)
        }
        pagedView.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(pagedView)

        headerRule.translatesAutoresizingMaskIntoConstraints = false
        headerBand.addSubview(headerRule)
        headerBand.accessibilityIdentifier = "fullScreen.book.headerBand"

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerTop,

            // The band is the paper behind the header and behind the reader's own
            // floating bar: while the chrome is on screen, a page's text is under
            // the paper, never showing through it.
            headerBand.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBand.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBand.topAnchor.constraint(equalTo: topAnchor),
            headerBand.bottomAnchor.constraint(equalTo: header.bottomAnchor),

            headerRule.leadingAnchor.constraint(equalTo: headerBand.leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: headerBand.trailingAnchor),
            headerRule.bottomAnchor.constraint(equalTo: headerBand.bottomAnchor),
            headerRule.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)),
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            titleLabel.topAnchor.constraint(equalTo: header.topAnchor, constant: 8),
            titleLabel.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: tocButton.leadingAnchor, constant: -8),

            appearanceButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            appearanceButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            appearanceButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            appearanceButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            tocButton.trailingAnchor.constraint(equalTo: appearanceButton.leadingAnchor, constant: -4),
            tocButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            tocButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            tocButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            header.heightAnchor.constraint(greaterThanOrEqualTo: tocButton.heightAnchor),

            placeholder.centerYAnchor.constraint(equalTo: contentHost.centerYAnchor),
            placeholder.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 24),
            placeholder.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -24),

            progressBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            progressBottom,
            progressBar.heightAnchor.constraint(equalToConstant: Self.progressHeight),

            progressLeadingLabel.leadingAnchor.constraint(equalTo: progressBar.leadingAnchor, constant: 24),
            progressLeadingLabel.centerYAnchor.constraint(equalTo: progressBar.centerYAnchor),
            progressTrailingLabel.trailingAnchor.constraint(equalTo: progressBar.trailingAnchor, constant: -24),
            progressTrailingLabel.centerYAnchor.constraint(equalTo: progressBar.centerYAnchor),
            progressLeadingLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: progressTrailingLabel.leadingAnchor,
                constant: -8
            ),

            footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: progressBar.topAnchor),
            footer.topAnchor.constraint(equalTo: previousButton.topAnchor, constant: -6),
            footer.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            previousButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 12),
            previousButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -6),
            previousButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            // One row, one baseline: the trailing button takes its band from
            // the leading one instead of floating at the footer's top edge.
            nextButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -12),
            nextButton.topAnchor.constraint(equalTo: previousButton.topAnchor),
            nextButton.bottomAnchor.constraint(equalTo: previousButton.bottomAnchor),

            pagedView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            pagedView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            pagedView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            pagedView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
        ])
        applyTheme()
        updateChrome()
    }

    /// Paged reading fills the body with the page and floats the header over it,
    /// so nothing on the page reserves space for chrome that is not there.
    /// Scrolling keeps the header and the Previous/Next footer in the flow.
    private func updateContentConstraints() {
        let paged = mode == .pages
        NSLayoutConstraint.deactivate(paged ? scrollContentConstraints : pagedContentConstraints)
        NSLayoutConstraint.activate(paged ? pagedContentConstraints : scrollContentConstraints)
        // A floating header shares the top band with the reader's own bar, so it
        // starts below that bar's items; the scrolling header is in the flow and
        // the safe area already accounts for them.
        headerTop.constant = paged ? Self.readerBarClearance : 0
        // A page's progress line sits at the page's edge; the scrolling footer is
        // in the flow over the reader's pill and is lifted clear of it.
        progressBottom.constant = paged ? 0 : -Self.floatingControlBand
        footer.isHidden = paged
        pagedView.isHidden = paged ? !chapterSource.isAvailable : true
        setNeedsLayout()
    }

    /// The page behind the chapter is book paper, not app chrome.
    private func paintPage() {
        contentHost.backgroundColor = appearance.backgroundColor(in: palette)
    }

    /// The page behind the chapter is book paper, not app chrome: the chapter
    /// header, the footer and the progress line keep the reading theme, and the
    /// reader's page keeps its ink.
    private func applyTheme() {
        let paper = appearance.backgroundColor(in: palette)
        let ink = appearance.textColor(in: palette)
        let secondary = appearance.secondaryTextColor(in: palette)
        backgroundColor = paper
        contentHost.backgroundColor = paper
        header.backgroundColor = paper
        headerBand.backgroundColor = paper
        footer.backgroundColor = paper
        progressBar.backgroundColor = paper
        headerRule.backgroundColor = secondary.withAlphaComponent(0.25)
        titleLabel.textColor = ink
        placeholder.textColor = secondary
        progressLeadingLabel.textColor = secondary
        progressTrailingLabel.textColor = secondary
        // A control on paper is tinted in the paper's own link ink, so the Aa and
        // table of contents read on sepia as they do on white.
        for button in [tocButton, appearanceButton, previousButton, nextButton] {
            button.tintColor = appearance.linkColor(in: palette)
        }
        onContentSurfaceChange?(contentSurface)
    }

    private func observeAppearanceChanges() {
        appearanceObserver = NotificationCenter.default.addObserver(
            forName: BookReaderAppearanceStore.didChangeNotification,
            object: appearanceStore,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.appearanceDidChange() }
        }
    }

    private func appearanceDidChange() {
        let next = appearanceStore.appearance
        guard next != appearance else { return }
        // The person's page, read before the layout underneath it changes: a
        // paper or a typeface change keeps the words on screen.
        let position = currentPosition() ?? lastKnownPosition
        let layoutChanged = next.layout != mode
        // Paper alone does not move the type: those pages are re-inked, not cut
        // again, so a theme change costs no layout.
        var paperOnly = next
        paperOnly.theme = appearance.theme
        let isPaperOnly = paperOnly == appearance
        appearance = next
        applyTheme()
        rebuildStyle()
        if layoutChanged {
            setLayout(next.layout, keeping: position)
        } else if mode == .pages {
            if isPaperOnly, let current = pages {
                let reinked = BookChapterPaginator.reink(current, source: chapterSource, style: style)
                pages = reinked
                pagedView.show(pages: reinked, character: positionCharacter ?? currentPageStartCharacter)
                updateProgress()
            } else {
                schedulePagination()
            }
        } else {
            chapterBody?.applyBookAppearance(appearance)
            setNeedsLayout()
        }
        paintPage()
    }

    /// The reader's sheet is presented by whichever controller owns this body.
    @objc private func presentAppearanceMenu() {
        guard let owner = nearestViewController else { return }
        let menu = BookReaderAppearanceMenuViewController(
            store: appearanceStore,
            palette: palette,
            textScale: readerPreferences.textScale,
            traits: traitCollection
        )
        let presenter = owner.presentedViewController ?? owner
        menu.presentation.apply(to: menu, source: appearanceButton)
        presenter.present(menu, animated: true)
    }

    private func updateChrome() {
        let chapter = document.book.chapters.indices.contains(chapterIndex)
            ? document.book.chapters[chapterIndex]
            : nil
        titleLabel.text = chapter?.title ?? document.title
        previousButton.isEnabled = chapterIndex > 0
        nextButton.isEnabled = chapterIndex + 1 < document.book.chapters.count
        tocButton.isEnabled = !tableOfContentsRows.isEmpty
        updateChapterAccessibility()
    }

    private func updateChapterAccessibility() {
        let chapter = document.book.chapters.indices.contains(chapterIndex)
            ? document.book.chapters[chapterIndex]
            : nil
        let position = "\(min(chapterIndex + 1, document.book.chapters.count)) of \(document.book.chapters.count)"
        titleLabel.accessibilityValue = position
        nextButton.accessibilityValue = chapter?.title
        previousButton.accessibilityValue = chapter?.title
    }

    private func setUpChromeForMode() {
        guard !hasSetUpChromeForMode else { return }
        hasSetUpChromeForMode = true
        // A paged book is read, not browsed: the page starts alone on screen,
        // and a tap in the middle brings the controls back.
        setChromeVisible(mode == .scrolling, animated: false)
    }

    /// Fades the body's header, the paper behind it, and asks the reader to fade
    /// its own controls. VoiceOver always keeps them: a control that cannot be
    /// found is a reader that cannot be left.
    private func setChromeVisible(_ visible: Bool, animated: Bool) {
        let hideForReading = ReaderChromeVisibility.isHidden(
            wantsHidden: !visible && mode == .pages,
            voiceOverRunning: UIAccessibility.isVoiceOverRunning
        )
        isChromeVisible = !hideForReading
        let chrome: [UIView] = [header, headerBand]
        // A hidden header must not take the tap that would bring it back.
        header.isUserInteractionEnabled = !hideForReading
        header.accessibilityElementsHidden = hideForReading
        let apply = {
            for view in chrome { view.alpha = hideForReading ? 0 : 1 }
        }
        if animated, !UIAccessibility.isReduceMotionEnabled {
            for view in chrome { view.isHidden = false }
            UIView.animate(withDuration: 0.22, animations: apply) { [weak self] _ in
                // A second tap during the fade is the newer answer.
                guard let self else { return }
                for view in chrome { view.isHidden = !self.isChromeVisible }
            }
        } else {
            apply()
            for view in chrome { view.isHidden = hideForReading }
        }
        onImmersiveChromeChange?(hideForReading)
    }

    /// The page's middle third is the page itself: it shows the chrome, or puts
    /// it away. A screen reader never loses the controls, so its activation can
    /// only bring them back.
    @objc private func toggleChrome() {
        guard mode == .pages else { return }
        guard !UIAccessibility.isVoiceOverRunning else {
            setChromeVisible(true, animated: false)
            return
        }
        setChromeVisible(!isChromeVisible, animated: true)
    }

    // MARK: - Table of contents

    private lazy var tableOfContentsRows: [BookTableOfContentsViewController.Row] = {
        guard !document.book.toc.isEmpty else {
            return document.book.chapters.map { .init(title: $0.title, level: 0, chapter: $0.index) }
        }
        // A row that names no chapter in the spine (a cover, a note outside the
        // reading order) would be a row that does nothing when tapped.
        return document.book.toc.compactMap { entry in
            guard let chapter = document.book.chapterIndex(forHref: entry.href) else { return nil }
            return .init(title: entry.title, level: entry.level, chapter: chapter)
        }
    }()

    @objc private func showTableOfContents() {
        guard !tableOfContentsRows.isEmpty, let host = nearestViewController else { return }
        let sheet = BookTableOfContentsViewController(
            bookTitle: document.book.title,
            rows: tableOfContentsRows,
            currentChapter: chapterIndex,
            palette: palette,
            appearance: appearance
        ) { [weak self] chapter in
            self?.showChapter(at: chapter, restoring: nil)
        }
        if let presentation = sheet.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        guard Router.note(sheet, from: host) else { return }
        host.present(sheet, animated: true)
    }

    /// Switches how the chapter is shown, staying on the words the person was
    /// reading. The Aa sheet writes the choice to the appearance store, so this
    /// is the one place the body follows it.
    private func setLayout(_ next: BookReadingLayout, keeping position: EPUBReadingPosition?) {
        guard next != mode else { return }
        let restore = position ?? lastKnownPosition
        if let restore { lastKnownPosition = restore }
        mode = next
        rebuildStyle()
        pages = nil
        paginatedTextSize = .zero
        positionCharacter = nil
        pendingRestore = restore
        updateContentConstraints()
        installChapterContent()
        setChromeVisible(next == .scrolling, animated: false)
        updateProgress()
    }
}

// MARK: - Chapters

extension BookReaderBody {
    private func installChapterContent() {
        chapterBody?.removeFromSuperview()
        chapterBody = nil
        scrollObservation = nil
        pages = nil
        paginatedTextSize = .zero
        positionCharacter = nil
        restoreAttempts = 0
        // The chapter's direction belongs to the whole body, so an unavailable
        // chapter's placeholder and the footer follow it too.
        if document.book.readsRightToLeft || chapterSource.isRightToLeft == true {
            semanticContentAttribute = .forceRightToLeft
        } else {
            semanticContentAttribute = .forceLeftToRight
        }

        let available = chapterSource.isAvailable
        placeholder.isHidden = available
        pagedView.isHidden = !available || mode != .pages
        footer.isHidden = mode == .pages
        guard available else {
            updateProgress()
            return
        }

        if mode == .pages {
            schedulePagination()
        } else {
            installChapterBody()
            observeChapterScrollView()
            pagedView.isHidden = true
        }
        updateProgress()
    }

    private func installChapterBody() {
        chapterBody?.removeFromSuperview()
        chapterBody = nil
        let body = NativeFullScreenMarkdownBody(
            content: chapterSource.markdown,
            themeID: themeID,
            palette: palette,
            reviewCommentSelectionRouter: selectionRouter,
            reviewCommentSourceContext: sourceContext,
            sourceFilePath: document.filePath,
            readerPreferences: readerPreferences,
            bookAppearance: appearance,
            perfSurface: .fullScreenMarkdown,
            mergeAdjacentTextSegments: false
        )
        body.translatesAutoresizingMaskIntoConstraints = false
        body.accessibilityIdentifier = "fullScreen.book.body"
        paintPage()
        contentHost.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: contentHost.topAnchor),
            body.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
        ])
        chapterBody = body
    }

    /// Opens `chapter`, saving where the person was in the chapter they leave.
    /// `landingAtEnd` opens the chapter at its last page, for a turn backwards.
    private func showChapter(
        at chapter: Int,
        restoring position: EPUBReadingPosition?,
        landingAtEnd: Bool = false
    ) {
        guard document.book.chapters.indices.contains(chapter), chapter != chapterIndex else { return }
        persistPosition()
        chapterIndex = chapter
        chapterSource = (try? document.book.source(forChapter: chapter)) ?? .unavailable
        pendingRestore = position
        installChapterContent()
        updateChrome()
        if let position, document.book.chapterIndex(forHref: position.chapterHref) == chapter {
            restoreStoredPosition(position)
        } else if mode == .scrolling, let body = chapterBody {
            body.restoreViewport(.top)
        }
        if landingAtEnd, mode == .pages, position == nil {
            pendingRestore = nil
            landOnLastPageOfChapter(scheduleIfNeeded: true)
        }
        updateProgress()
    }

    /// A page turn past the last page of a chapter, or before the first: the
    /// neighbouring chapter, at the edge the turn was heading for.
    private func turnChapter(_ turn: BookPageTurn) {
        switch turn {
        case .forward:
            let next = chapterIndex + 1
            guard next < document.book.chapters.count else {
                pagedView.cancelChapterTurn()
                return
            }
            showChapter(at: next, restoring: nil)
        case .backward:
            let previous = chapterIndex - 1
            guard previous >= 0 else {
                pagedView.cancelChapterTurn()
                return
            }
            showChapter(at: previous, restoring: nil, landingAtEnd: true)
        }
    }

    @objc private func previousChapter() {
        showChapter(at: chapterIndex - 1, restoring: nil)
    }

    @objc private func nextChapter() {
        showChapter(at: chapterIndex + 1, restoring: nil)
    }
}

// MARK: - Pages

extension BookReaderBody {
    /// Content margins inside one page: the appearance's measure, plus the room
    /// the progress line needs at the foot.
    ///
    /// The floating header and the reader's own bar are not reserved: while they
    /// are on screen they sit on the opaque band, over the first lines of the
    /// page, and when they fade the page is already where it belongs — a page
    /// that starts at the top edge instead of a band-height below it. Reserving
    /// the band would cost a phone a sixth of its page, and a landscape screen
    /// nearly half.
    private var pageInsets: UIEdgeInsets {
        let measure = appearance.pageInsets(
            for: contentHost.bounds.width,
            scale: readerPreferences.textScale,
            traits: traitCollection
        )
        return UIEdgeInsets(
            top: measure.top,
            left: measure.left,
            bottom: measure.bottom + Self.progressHeight,
            right: measure.right
        )
    }

    /// Re-paginates when the space the pages are laid out in changed: a rotation,
    /// a split-view resize, or a text-size change that moved the margins.
    private func updatePagedGeometry() {
        guard mode == .pages, chapterSource.isAvailable, contentHost.bounds.width > 0 else { return }
        let size = pagedView.textSize(in: contentHost.bounds.size, insets: pageInsets)
        guard size != paginatedTextSize else { return }
        schedulePagination()
    }

    private func schedulePagination() {
        guard mode == .pages, !isPaginationScheduled else { return }
        isPaginationScheduled = true
        // The page view is loading its own layout; rebuilding its pages inside
        // this pass would invalidate the layout it is running.
        DispatchQueue.main.async { [weak self] in
            self?.isPaginationScheduled = false
            self?.paginate()
        }
    }

    /// Lays the chapter out, landing on the position the body was asked for or,
    /// on a re-pagination, on the page the person was reading.
    private func paginate() {
        guard mode == .pages, chapterSource.isAvailable, contentHost.bounds.width > 0 else { return }
        // The font metrics come from the body's own traits, and this is the first
        // layout that asks for them: the style built at init has no traits, and
        // the text size a page is set at must be the one the page was measured in.
        rebuildStyle()
        let insets = pageInsets
        let area = pagedView.textSize(in: contentHost.bounds.size, insets: insets)
        guard area.width > 1, area.height > 1 else { return }
        // The page on screen before this layout, so a re-pagination lands on the
        // same words.
        let visibleStart = pages.map { _ in currentPageStartCharacter }
        let restore = pendingRestore
        paginatedTextSize = area
        pagedView.contentInsets = insets
        let built = BookChapterPaginator.layout(source: chapterSource, style: style, pageSize: area)
        pages = built
        let character = restore.map {
            built.characterOffset(
                forBlockOrdinal: $0.blockOrdinal,
                offset: $0.offset,
                unit: $0.unit
            )
        }
            ?? positionCharacter
            ?? visibleStart
            ?? 0
        pendingRestore = nil
        pagedView.show(pages: built, character: character)
        // A restore sets the position; a re-pagination keeps whatever the person
        // was reading, so only the form of the page changed, not the position.
        if restore != nil {
            positionCharacter = character
        }
        updateProgress()
    }

    /// The character the page on screen starts with.
    private var currentPageStartCharacter: Int {
        guard let pages, pages.pageRanges.indices.contains(pagedView.pageIndex) else { return 0 }
        return pages.pageRanges[pagedView.pageIndex].location
    }

    /// A chapter that opens from the back: its last page, once the pages exist.
    private func landOnLastPageOfChapter(scheduleIfNeeded: Bool) {
        if let pages, pages.pageCount > 0 {
            pagedView.show(page: pages.pageCount - 1, animated: false)
            return
        }
        guard scheduleIfNeeded else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let pages = self.pages, pages.pageCount > 0 else { return }
            self.pagedView.show(page: pages.pageCount - 1, animated: false)
            self.updateProgress()
        }
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard mode == .pages else { return false }
        return pagedView.accessibilityScroll(direction)
    }

    private func rebuildStyle() {
        style = BookPageStyle(
            appearance: appearance,
            palette: palette,
            textScale: readerPreferences.textScale,
            traits: traitCollection
        )
    }
}

// MARK: - Position

extension BookReaderBody {
    /// The body's own position, in the chart the store keeps: which block of
    /// this chapter the reading is in, and how far into it. Paged reading
    /// reports the block the page starts in and the characters into it;
    /// scrolling reports the block at the top of the viewport and the points.
    private func currentPosition() -> EPUBReadingPosition? {
        guard document.book.chapters.indices.contains(chapterIndex),
              !isRestoringPosition else { return nil }
        let href = document.book.chapters[chapterIndex].href
        if mode == .pages {
            guard let pages, !pages.isEmpty else { return nil }
            let character = positionCharacter ?? currentPageStartCharacter
            let (ordinal, offset) = pages.storedPosition(forCharacter: character)
            return EPUBReadingPosition(
                chapterHref: href,
                blockOrdinal: ordinal,
                offset: offset,
                unit: .characters
            )
        }
        guard let body = chapterBody else { return nil }
        let blockCount = chapterSource.blocks.count
        guard blockCount > 0 else { return nil }
        let intent = body.viewportIntent
        let anchor: FullScreenMarkdownViewportAnchor?
        switch intent {
        case .detached(let detached):
            anchor = detached
        case .top, .tail, nil:
            anchor = nil
        }
        let ordinal: Int
        let offset: Double
        if let anchor, let segment = anchor.segmentID {
            ordinal = chapterSource.blocks.lastIndex {
                $0.markdownStartLine <= segment.sourceStartLine
            } ?? 0
            offset = Double(anchor.offsetInItem)
        } else if case .tail = intent {
            ordinal = blockCount - 1
            offset = 0
        } else {
            ordinal = 0
            offset = 0
        }
        return EPUBReadingPosition(
            chapterHref: href,
            blockOrdinal: min(max(ordinal, 0), blockCount - 1),
            offset: offset,
            unit: .points
        )
    }

    private func persistPosition() {
        guard let position = currentPosition() else { return }
        lastKnownPosition = position
        positionStore.save(position, for: document.positionKey)
    }

    private func restoreStoredPosition(_ position: EPUBReadingPosition?) {
        guard let position,
              document.book.chapterIndex(forHref: position.chapterHref) == chapterIndex,
              chapterSource.blocks.indices.contains(position.blockOrdinal) else { return }
        pendingRestore = position
        applyPendingRestore()
    }

    /// Hands the stored block to the chapter body once it can place it. In paged
    /// reading the pages themselves consume it, because a page cannot be chosen
    /// before the chapter has a layout.
    private func applyPendingRestore() {
        guard mode == .scrolling,
              let position = pendingRestore,
              bounds.width > 0,
              document.book.chapterIndex(forHref: position.chapterHref) == chapterIndex,
              chapterSource.blocks.indices.contains(position.blockOrdinal),
              let body = chapterBody else { return }
        pendingRestore = nil
        restoreAttempts += 1
        let block = chapterSource.blocks[position.blockOrdinal]
        isRestoringPosition = true
        let anchor = FullScreenMarkdownViewportAnchor(
            segmentID: MarkdownReaderSegmentID(
                kind: Self.segmentKind(for: block.kind),
                sourceStartLine: block.markdownStartLine,
                occurrenceOrdinal: 0
            ),
            offsetInItem: offsetInItem(of: position),
            absoluteOffset: 0
        )
        body.restoreViewport(.detached(anchor))
        // The restore write lands on a later layout pass; `viewportIntent` reads
        // nil until it does, so the position cannot be saved as offset 0. A
        // chapter that was only just built cannot reach a block past the height
        // it has laid out, so the ask is repeated until the viewport arrives.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let reached = self.blockOrdinal(of: body.viewportIntent).map {
                abs($0 - position.blockOrdinal) <= 1
            } ?? false
            if !reached, self.restoreAttempts < Self.maximumRestoreAttempts {
                self.pendingRestore = position
                self.setNeedsLayout()
                return
            }
            self.isRestoringPosition = false
        }
    }

    /// How many layout passes a freshly built chapter gets to open at its block.
    private static let maximumRestoreAttempts = 12

    /// The scrolling chapter's distance into a stored block, in points. A
    /// position the pages saved counts characters, which is a distance the
    /// chapter cannot scroll to, so it is measured through the block itself: the
    /// block's own type at the chapter's own width turns the character into the
    /// line it is on. A block with no text of its own opens at its top.
    private func offsetInItem(of position: EPUBReadingPosition) -> CGFloat {
        guard position.unit == .characters else { return CGFloat(position.offset) }
        let styled = BookChapterPaginator.styledBlockText(
            source: chapterSource,
            ordinal: position.blockOrdinal,
            style: style
        )
        guard let measured = BookBlockMeasure.measure(styled, width: max(contentHost.bounds.width, 1)) else {
            return 0
        }
        let character = min(max(Int(position.offset.rounded(.down)), 0), max(styled.length - 1, 0))
        return measured.point(atCharacter: character)
    }

    /// The block a viewport intent names, in this chapter's blocks.
    private func blockOrdinal(of intent: FullScreenMarkdownViewportIntent?) -> Int? {
        guard case .detached(let anchor)? = intent, let segment = anchor.segmentID else { return nil }
        return chapterSource.blocks.lastIndex { $0.markdownStartLine <= segment.sourceStartLine }
    }

    private static func segmentKind(for kind: EPUBChapterBlock.Kind) -> MarkdownReaderSegmentID.Kind {
        switch kind {
        case .text: .text
        case .code: .code
        case .table: .table
        case .thematicBreak: .thematicBreak
        }
    }

    /// Copy and Share read the chapter that is on screen, not the one the
    /// content was built with.
    var chapterText: String {
        chapterSource.isAvailable ? chapterSource.markdown : ""
    }
}

// MARK: - Progress

extension BookReaderBody {
    private func updateProgress() {
        guard mode == .pages else {
            updateScrollProgress()
            return
        }
        guard let pages, !pages.isEmpty, pages.pageRanges.indices.contains(pagedView.pageIndex) else {
            setProgress(leading: "", trailing: "", spoken: nil)
            return
        }
        let page = pagedView.pageIndex + 1
        let leading = String(localized: "Page \(page) of \(pages.pageCount)")
        let words = pages.words(fromCharacter: pages.pageRanges[pagedView.pageIndex].location)
        let minutes = Int((Double(words) / Self.wordsPerMinute).rounded())
        let atChapterCap = pages.continues && pagedView.pageIndex == pages.pageCount - 1
        let trailing: String
        if atChapterCap {
            // The pages stopped at the cap; the chapter does not end here.
            trailing = String(localized: "Chapter continues")
        } else {
            trailing = minutes < 1
                ? String(localized: "<1 min left in chapter")
                : String(localized: "\(minutes) min left in chapter")
        }
        setProgress(leading: leading, trailing: trailing, spoken: "\(leading), \(trailing)")
    }

    /// Scrolling keeps one chapter in the viewport, so the line answers how far
    /// through the chapter the person is.
    private func updateScrollProgress() {
        guard let scrollView = chapterScrollView(), chapterSource.isAvailable else {
            setProgress(leading: "", trailing: "", spoken: nil)
            return
        }
        let scrollable = scrollView.contentSize.height
            - scrollView.bounds.height
            + scrollView.adjustedContentInset.top
            + scrollView.adjustedContentInset.bottom
        let offset = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        let fraction = scrollable > 1 ? min(max(offset / scrollable, 0), 1) : 0
        let percent = Int((fraction * 100).rounded())
        guard percent != scrollProgressPercent else { return }
        scrollProgressPercent = percent
        let leading = String(localized: "\(percent)% of chapter")
        setProgress(leading: leading, trailing: "", spoken: leading)
    }

    private func setProgress(leading: String, trailing: String, spoken: String?) {
        progressLeadingLabel.text = leading
        progressTrailingLabel.text = trailing
        progressBar.accessibilityLabel = spoken
        progressBar.isHidden = spoken == nil
    }

    private func chapterScrollView() -> UIScrollView? {
        guard let body = chapterBody else { return nil }
        var queue: [UIView] = [body]
        while let view = queue.popLast() {
            if let scrollView = view as? UIScrollView { return scrollView }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }

    private func observeChapterScrollView() {
        scrollObservation = nil
        scrollProgressPercent = -1
        guard let scrollView = chapterScrollView() else { return }
        scrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.updateScrollProgress()
            }
        }
    }
}

// MARK: - ReaderBody

extension BookReaderBody: ReaderBody {
    func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        readerPreferences = preferences
        rebuildStyle()
        if mode == .scrolling {
            chapterBody?.applyReaderPreferences(preferences)
            setNeedsLayout()
        } else {
            schedulePagination()
        }
    }

    var viewportIntent: FullScreenMarkdownViewportIntent? {
        // The reader asks for the position when it leaves or rebuilds; a book
        // remembers it across launches, which the reader's intent cannot carry.
        persistPosition()
        return chapterBody?.viewportIntent
    }

    @discardableResult
    func restoreViewport(_ intent: FullScreenMarkdownViewportIntent) -> Bool {
        chapterBody?.restoreViewport(intent) ?? false
    }

    var liveCopyText: String? {
        let text = chapterText
        return text.isEmpty ? nil : text
    }
}
