import UIKit

/// Inline mermaid diagram renderer for the chat timeline.
///
/// Shows a rendered diagram when the code fence is closed, or falls back
/// to a syntax-highlighted code block while the fence is still open during
/// streaming. Parses and rasterizes via `DocumentRenderPipeline` +
/// `MermaidRenderer` on a background thread, then displays the
/// resulting image.
///
/// Tap opens `FullScreenCodeViewController` with pinch-to-zoom and full
/// export support (image, PDF, source). No inline zoom.
///
/// The diagram is laid out for the bubble's width (renderers pick the
/// arrangement that shows largest there) and shown whole at its full
/// height, with its text at reading size: `MermaidInlinePresentation`
/// shrinks it only a little to fit, and one still wider than the bubble
/// scrolls sideways (vertical drags stay with the timeline). Full screen
/// lays out for its own width and opens at the same reading size. No height is reserved until the view knows a
/// real width, so a row never changes height when it first settles. When the
/// width changes after a raster is shown, that raster stays up until the
/// width settles; then the diagram is laid out once at the final width.
@MainActor
final class NativeMermaidBlockView: UIView {
    struct RasterResult: @unchecked Sendable {
        let image: UIImage
        let size: CGSize
    }

    struct Rasterizer: Sendable {
        let renderSync: @Sendable (String, CGFloat, RenderTheme) -> RasterResult?
        let renderAsync: @Sendable (String, CGFloat, RenderTheme) async -> RasterResult?

        static let live = Self(
            renderSync: { code, availableWidth, theme in
                DocumentRenderPipeline.renderInlineGraphicalImage(
                    parser: MermaidParser(),
                    renderer: MermaidRenderer(),
                    text: code,
                    config: NativeMermaidBlockView.configuration(theme: theme, availableWidth: availableWidth)
                ).map { RasterResult(image: $0.image, size: $0.size) }
            },
            renderAsync: { code, availableWidth, theme in
                #if DEBUG
                await NativeMermaidBlockView.testHooks.beforeAsyncRaster?(code)
                #endif
                return await Task.detached(priority: .userInitiated) {
                    DocumentRenderPipeline.renderInlineGraphicalImage(
                        parser: MermaidParser(),
                        renderer: MermaidRenderer(),
                        text: code,
                        config: NativeMermaidBlockView.configuration(theme: theme, availableWidth: availableWidth)
                    ).map { RasterResult(image: $0.image, size: $0.size) }
                }.value
            }
        )
    }

    /// Inline layout: the bubble width, so the renderer picks the
    /// arrangement that shows largest in the bubble.
    nonisolated static func configuration(theme: RenderTheme, availableWidth: CGFloat) -> RenderConfiguration {
        DocumentRenderPipeline.mermaidConfiguration(theme: theme, availableWidth: availableWidth)
    }

    // MARK: - Subviews

    /// Code block shown while the fence is open (streaming) or on parse failure.
    private let codeBlockView = NativeCodeBlockView()

    /// The diagram's card: a solid rounded background the diagram scrolls
    /// and fades inside.
    private let diagramCardView: UIView = {
        let view = UIView()
        view.clipsToBounds = true
        view.isAccessibilityElement = false
        view.layer.cornerRadius = 8
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    /// A diagram wider than the bubble scrolls sideways in the card, fading
    /// at the edge it continues past; vertical drags stay with the timeline.
    /// Tap opens fullscreen for zoom/export.
    private let diagramScrollView: HorizontalPanPassthroughScrollView = {
        let view = HorizontalPanPassthroughScrollView()
        view.fadesOverflowingEdges = true
        view.showsHorizontalScrollIndicator = true
        view.showsVerticalScrollIndicator = false
        view.alwaysBounceHorizontal = false
        view.alwaysBounceVertical = false
        view.isDirectionalLockEnabled = true
        view.contentInsetAdjustmentBehavior = .never
        view.clipsToBounds = true
        view.isAccessibilityElement = false
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    /// Whole-diagram raster, framed by `MermaidInlinePresentation`.
    private let diagramImageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.isAccessibilityElement = false
        return iv
    }()

    /// Active only while showing the rendered diagram. A direct self-height
    /// constraint makes stack/scroll relayout more reliable after async renders.
    private var diagramHeightConstraint: NSLayoutConstraint?

    // MARK: - State

    private struct RasterRequest: Equatable {
        let code: String
        let rasterWidth: CGFloat
        let renderThemeIdentity: String
        let usesExactWidth: Bool
    }

    private let rasterizer: Rasterizer
    private var currentCode: String?
    private var currentPalette: ThemePalette?
    private var isShowingDiagram = false
    var isDisplayingRenderedDiagram: Bool { isShowingDiagram }
    /// Natural (unscaled) diagram size from the latest successful render.
    /// Used to recompute inline height if the view width changes later.
    private var renderedDiagramNaturalSize: CGSize?
    /// `maxWidth` passed to the last finished raster. Layout may later
    /// settle wider than the estimated width used at apply time.
    private var desiredRasterRequest: RasterRequest?
    private var displayedRasterRequest: RasterRequest?
    /// Exact in-flight request so layout cannot start a duplicate render.
    private var inFlightRasterRequest: RasterRequest?
    private var rasterRequestGeneration: UInt = 0
    /// A diagram applied before the view had a real width. It is laid out
    /// on the first layout pass that has one, never at a guessed width.
    private var pendingDiagram: (palette: ThemePalette, isSync: Bool)?
    private var requiresExactRasterWidth = false
    private var renderTask: Task<Void, Never>?
    /// Lays the shown diagram out again once a width change settles.
    private let resizeSettle = MermaidWidthSettle()
    /// The shown raster outlived the turn that installed it, so it has been
    /// on screen. Width changes in that same turn are the host still
    /// settling its first layout, not a resize.
    private var rasterHasBeenOnScreen = false
    /// The host asked for a synchronous render (exports, static readers).
    private var rendersSynchronously = false
    private var reviewCommentSelectionRouter: ReviewCommentSelectionRouter?
    private var reviewCommentSourceContext: ReviewCommentSourceContext?

    /// Timeline bubbles ignore small constraint jitter. Reader calls supply an
    /// explicit canonical width and use only half-point pixel-rounding slop.
    private static let timelineRasterWidthSlop: CGFloat = 8
    private static let exactReaderRasterWidthSlop: CGFloat = 0.5

    #if DEBUG
    /// Ordering seams for tests that must control when the live async raster
    /// runs and observe when it lands. Both receive the diagram source so a test
    /// can act on its own fixture only; other views rendering concurrently are
    /// not held or reported.
    struct TestHooks: Sendable {
        /// Awaited before the live async rasterizer starts.
        var beforeAsyncRaster: (@Sendable (String) async -> Void)?
        /// Called on the main actor after a rendered diagram has been installed.
        var didShowDiagram: (@Sendable @MainActor (String) -> Void)?
    }

    nonisolated private static let testHooksLock = NSLock()
    nonisolated(unsafe) private static var installedTestHooks = TestHooks()
    nonisolated static var testHooks: TestHooks {
        get { testHooksLock.withLock { installedTestHooks } }
        set { testHooksLock.withLock { installedTestHooks = newValue } }
    }
    private var debugRenderCount = 0
    private var debugApplyAsDiagramCallCount = 0
    private var debugInvalidateTimelineLayoutCount = 0
    #endif

    // MARK: - Init

    override init(frame: CGRect) {
        rasterizer = .live
        super.init(frame: frame)
        setupViews()
    }

    init(rasterizer: Rasterizer) {
        self.rasterizer = rasterizer
        super.init(frame: .zero)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false

        codeBlockView.translatesAutoresizingMaskIntoConstraints = false
        codeBlockView.prepareForGraphicalPlaceholder()
        addSubview(codeBlockView)

        diagramCardView.isHidden = true
        diagramScrollView.addSubview(diagramImageView)
        diagramCardView.addSubview(diagramScrollView)
        addSubview(diagramCardView)

        // Tap to open fullscreen — same pattern as NativeMarkdownImageView
        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        diagramScrollView.addGestureRecognizer(tapGesture)

        let diagramHeight = heightAnchor.constraint(equalToConstant: 200)
        diagramHeight.isActive = false
        diagramHeightConstraint = diagramHeight

        NSLayoutConstraint.activate([
            // Code block fills self
            codeBlockView.topAnchor.constraint(equalTo: topAnchor),
            codeBlockView.leadingAnchor.constraint(equalTo: leadingAnchor),
            codeBlockView.trailingAnchor.constraint(equalTo: trailingAnchor),
            codeBlockView.bottomAnchor.constraint(equalTo: bottomAnchor),

            // The card fills self while the container height is driven by
            // `diagramHeightConstraint` when the rendered diagram is visible.
            diagramCardView.topAnchor.constraint(equalTo: topAnchor),
            diagramCardView.leadingAnchor.constraint(equalTo: leadingAnchor),
            diagramCardView.trailingAnchor.constraint(equalTo: trailingAnchor),
            diagramCardView.bottomAnchor.constraint(equalTo: bottomAnchor),
            diagramScrollView.topAnchor.constraint(equalTo: diagramCardView.topAnchor),
            diagramScrollView.leadingAnchor.constraint(equalTo: diagramCardView.leadingAnchor),
            diagramScrollView.trailingAnchor.constraint(equalTo: diagramCardView.trailingAnchor),
            diagramScrollView.bottomAnchor.constraint(equalTo: diagramCardView.bottomAnchor),
        ])
    }

    private func layoutDiagramContent() {
        guard let naturalSize = renderedDiagramNaturalSize, bounds.width > 0 else { return }
        let presentation = MermaidInlinePresentation(naturalSize: naturalSize, availableWidth: bounds.width)
        diagramImageView.frame = presentation.imageFrame
        let contentSize = CGSize(width: presentation.contentWidth, height: presentation.height)
        // A diagram that fits leaves every drag to the views around it.
        diagramScrollView.isScrollEnabled = presentation.contentWidth > bounds.width + 0.5
        if diagramScrollView.contentSize != contentSize {
            diagramScrollView.contentSize = contentSize
            // A new diagram, or a new width, starts at its leading edge.
            diagramScrollView.contentOffset = .zero
            // The edge fade follows the content size at the next layout.
            diagramScrollView.setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        if let pending = pendingDiagram, bounds.width > 0, let code = currentCode {
            pendingDiagram = nil
            if pending.isSync {
                renderDiagramSync(code: code, palette: pending.palette, explicitWidth: nil)
            } else {
                renderDiagram(code: code, palette: pending.palette, explicitWidth: nil)
            }
            return
        }

        // Async renders can complete before Auto Layout settles the final
        // message-bubble width. Keep the current bitmap's height in sync
        // immediately, then redraw if this width is not what we rastered.
        guard isShowingDiagram, bounds.width > 0 else { return }

        if let naturalSize = renderedDiagramNaturalSize,
           naturalSize.width > 0,
           naturalSize.height > 0 {
            updateDiagramHeight(
                naturalSize: naturalSize,
                availableWidth: bounds.width
            )
        }
        layoutDiagramContent()

        guard rasterWidthMismatch(bounds.width) else {
            resizeSettle.cancel()
            return
        }
        // A raster already on screen is resizing (rotation, split view,
        // Stage Manager): keep showing it scaled and lay out once the width
        // stops changing, not at every step. Until then the new width is the
        // one it first shows at, so lay out now.
        if displayedRasterRequest != nil, rasterHasBeenOnScreen {
            resizeSettle.schedule { [weak self] in self?.relayoutForCurrentWidth() }
        } else {
            relayoutForCurrentWidth()
        }
    }

    private func relayoutForCurrentWidth() {
        guard isShowingDiagram, bounds.width > 0, rasterWidthMismatch(bounds.width),
              let code = currentCode else { return }
        applyAsDiagram(
            code: code,
            palette: currentPalette ?? ThemeRuntimeState.currentPalette(),
            availableWidth: requiresExactRasterWidth ? bounds.width : nil
        )
    }

    // MARK: - Public API

    /// Show as a code block (streaming / fence still open).
    func applyAsCode(language: String?, code: String, palette: ThemePalette, isOpen: Bool) {
        let wasShowingDiagram = isShowingDiagram

        invalidateRasterRequest()
        pendingDiagram = nil
        resizeSettle.cancel()
        rendersSynchronously = false

        codeBlockView.isHidden = false
        diagramCardView.isHidden = true
        diagramHeightConstraint?.isActive = false
        isShowingDiagram = false
        renderedDiagramNaturalSize = nil
        requiresExactRasterWidth = false
        currentPalette = palette
        // A reused cell must not frame the next diagram with the previous
        // image before its own raster arrives.
        diagramImageView.image = nil
        clearDiagramAccessibility()

        codeBlockView.apply(language: language, code: code, palette: palette, isOpen: isOpen)
        currentCode = code

        if wasShowingDiagram {
            invalidateTimelineLayout()
        }
    }

    /// Render synchronously on the current thread. Used by export paths that
    /// snapshot the view immediately after layout — async rendering would
    /// complete after the snapshot, producing blank boxes.
    func applyAsDiagramSync(
        code: String,
        palette: ThemePalette,
        availableWidth explicitWidth: CGFloat? = nil
    ) {
        #if DEBUG
        debugApplyAsDiagramCallCount += 1
        #endif
        renderDiagramSync(code: code, palette: palette, explicitWidth: explicitWidth)
    }

    private func renderDiagramSync(code: String, palette: ThemePalette, explicitWidth: CGFloat?) {
        resizeSettle.cancel()
        rendersSynchronously = true
        let usesExactWidth = explicitWidth != nil
        currentCode = code
        currentPalette = palette
        guard let availableWidth = resolvedAvailableWidth(explicitWidth) else {
            deferUntilWidth(palette: palette, isSync: true)
            return
        }
        pendingDiagram = nil
        let theme = palette.renderTheme
        let request = RasterRequest(
            code: code,
            rasterWidth: availableWidth,
            renderThemeIdentity: theme.renderIdentity,
            usesExactWidth: usesExactWidth
        )
        applyDiagramChrome(palette)
        requiresExactRasterWidth = usesExactWidth
        guard let generation = beginRasterRequest(request, replacesInFlight: true) else { return }
        #if DEBUG
        debugRenderCount += 1
        #endif

        guard let result = rasterizer.renderSync(code, availableWidth, theme) else {
            guard rasterRequestIsCurrent(request, generation: generation) else { return }
            showAsCodeFallback(code: code, palette: palette)
            return
        }
        guard rasterRequestIsCurrent(request, generation: generation) else { return }

        showDiagram(
            result,
            palette: palette,
            request: request,
            invalidateHostLayout: false
        )
    }

    /// Render as a diagram (fence closed, not streaming).
    func applyAsDiagram(
        code: String,
        palette: ThemePalette,
        availableWidth explicitWidth: CGFloat? = nil
    ) {
        #if DEBUG
        debugApplyAsDiagramCallCount += 1
        #endif
        renderDiagram(code: code, palette: palette, explicitWidth: explicitWidth)
    }

    private func renderDiagram(code: String, palette: ThemePalette, explicitWidth: CGFloat?) {
        resizeSettle.cancel()
        currentPalette = palette
        currentCode = code
        let usesExactWidth = explicitWidth != nil
        guard let availableWidth = resolvedAvailableWidth(explicitWidth) else {
            deferUntilWidth(palette: palette, isSync: false)
            return
        }
        pendingDiagram = nil
        let theme = palette.renderTheme
        let request = RasterRequest(
            code: code,
            rasterWidth: availableWidth,
            renderThemeIdentity: theme.renderIdentity,
            usesExactWidth: usesExactWidth
        )
        applyDiagramChrome(palette)
        requiresExactRasterWidth = usesExactWidth
        guard let generation = beginRasterRequest(request) else { return }
        #if DEBUG
        debugRenderCount += 1
        #endif
        guard reserveDiagramHeightFromLayout(
            code: code,
            availableWidth: availableWidth,
            theme: theme
        ) else {
            showAsCodeFallback(code: code, palette: palette)
            return
        }
        renderTask = Task { [weak self] in
            guard let self else { return }

            let result = await self.rasterizer.renderAsync(code, availableWidth, theme)

            guard !Task.isCancelled,
                  self.rasterRequestIsCurrent(request, generation: generation) else { return }

            guard let result else {
                self.showAsCodeFallback(code: code, palette: palette)
                return
            }

            self.showDiagram(
                result,
                palette: palette,
                request: request,
                invalidateHostLayout: true
            )
        }
    }

    /// The host now knows the width it will show this view at. A diagram
    /// that was waiting for a width lays out at it, so the host's first
    /// measurement already includes the diagram's height. Until a raster has
    /// been on screen the latest host width wins: SwiftUI lays a view out at
    /// a passing width or two before the one it shows.
    func adoptHostLayoutWidth(_ width: CGFloat) {
        guard let code = currentCode, width.isFinite, width > 0 else { return }
        if let pending = pendingDiagram {
            if pending.isSync {
                renderDiagramSync(code: code, palette: pending.palette, explicitWidth: width)
            } else {
                renderDiagram(code: code, palette: pending.palette, explicitWidth: width)
            }
            return
        }
        guard isShowingDiagram, !rasterHasBeenOnScreen,
              let desired = desiredRasterRequest,
              abs(desired.rasterWidth - width) > Self.exactReaderRasterWidthSlop else { return }
        let palette = currentPalette ?? ThemeRuntimeState.currentPalette()
        if rendersSynchronously {
            renderDiagramSync(code: code, palette: palette, explicitWidth: width)
        } else {
            renderDiagram(code: code, palette: palette, explicitWidth: width)
        }
    }

    /// Configure review-comment selection forwarding on the inner code block.
    func configureReviewCommentSelection(
        router: ReviewCommentSelectionRouter?,
        sourceContext: ReviewCommentSourceContext?
    ) {
        reviewCommentSelectionRouter = router
        reviewCommentSourceContext = sourceContext
        codeBlockView.configureReviewCommentSelection(
            router: router,
            sourceContext: sourceContext
        )
    }

    // MARK: - Private

    /// The width this view will be shown at: the caller's, else its own or
    /// its container's bounds. Nil while detached and unsized; the layout
    /// depends on width, so there is nothing safe to guess.
    private func resolvedAvailableWidth(_ explicitWidth: CGFloat? = nil) -> CGFloat? {
        if let explicitWidth, explicitWidth.isFinite, explicitWidth > 0 {
            return explicitWidth
        }
        if bounds.width > 0 { return bounds.width }
        if let width = superview?.bounds.width, width > 0 { return width }
        return nil
    }

    /// Drops any older request and waits for `layoutSubviews` to supply a
    /// real width. The view keeps showing what it showed before.
    private func deferUntilWidth(palette: ThemePalette, isSync: Bool) {
        if desiredRasterRequest != nil || inFlightRasterRequest != nil {
            rasterRequestGeneration &+= 1
            renderTask?.cancel()
            renderTask = nil
            desiredRasterRequest = nil
            inFlightRasterRequest = nil
        }
        pendingDiagram = (palette, isSync)
        setNeedsLayout()
    }

    private func rasterWidthMismatch(
        _ width: CGFloat,
        usesExactWidth: Bool? = nil
    ) -> Bool {
        let exact = usesExactWidth ?? requiresExactRasterWidth
        let slop = exact
            ? Self.exactReaderRasterWidthSlop
            : Self.timelineRasterWidthSlop
        if let inFlight = inFlightRasterRequest,
           abs(width - inFlight.rasterWidth) <= slop {
            return false
        }
        if let displayed = displayedRasterRequest,
           abs(width - displayed.rasterWidth) <= slop {
            return false
        }
        return true
    }

    private func beginRasterRequest(
        _ request: RasterRequest,
        replacesInFlight: Bool = false
    ) -> UInt? {
        if desiredRasterRequest != request {
            rasterRequestGeneration &+= 1
            renderTask?.cancel()
            renderTask = nil
            inFlightRasterRequest = nil
            desiredRasterRequest = request
        }
        if displayedRasterRequest == request, diagramImageView.image != nil {
            return nil
        }
        if inFlightRasterRequest == request, !replacesInFlight {
            return nil
        }
        if replacesInFlight {
            renderTask?.cancel()
            renderTask = nil
        }
        inFlightRasterRequest = request
        return rasterRequestGeneration
    }

    private func rasterRequestIsCurrent(_ request: RasterRequest, generation: UInt) -> Bool {
        generation == rasterRequestGeneration
            && desiredRasterRequest == request
            && inFlightRasterRequest == request
    }

    private func invalidateRasterRequest() {
        rasterRequestGeneration &+= 1
        renderTask?.cancel()
        renderTask = nil
        desiredRasterRequest = nil
        displayedRasterRequest = nil
        inFlightRasterRequest = nil
    }

    /// Fence-close reservation: activate the layout-cache height before the
    /// async raster arrives so the image swap does not change cell height.
    /// Same inline raster budget and the same available width as the
    /// rasterizer call it reserves for, so both resolve to one cached layout.
    @discardableResult
    private func reserveDiagramHeightFromLayout(
        code: String,
        availableWidth: CGFloat,
        theme: RenderTheme
    ) -> Bool {
        let layout = DocumentRenderPipeline.layoutGraphical(
            parser: MermaidParser(),
            renderer: MermaidRenderer(),
            text: code,
            config: Self.configuration(theme: theme, availableWidth: availableWidth)
        )
        guard DocumentRenderPipeline.inlineRasterBudget.fittingScale(
                pointSize: layout.size,
                preferredScale: 2
              ) != nil else {
            return false
        }

        renderedDiagramNaturalSize = layout.size
        let width = bounds.width > 0 ? bounds.width : availableWidth
        let heightOrRevealChanged = updateDiagramHeight(
            naturalSize: layout.size,
            availableWidth: width
        )
        diagramHeightConstraint?.isActive = true
        codeBlockView.isHidden = true
        diagramCardView.isHidden = false
        isShowingDiagram = true
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        superview?.setNeedsLayout()
        if heightOrRevealChanged {
            invalidateTimelineLayout()
        }
        return true
    }

    private func applyDiagramChrome(_ palette: ThemePalette) {
        diagramCardView.backgroundColor = palette.ui.bgHighlight
    }

    private func showDiagram(
        _ result: RasterResult,
        palette: ThemePalette,
        request: RasterRequest,
        invalidateHostLayout: Bool
    ) {
        let naturalSize = result.size
        renderedDiagramNaturalSize = naturalSize
        displayedRasterRequest = request
        inFlightRasterRequest = nil
        renderTask = nil
        rasterHasBeenOnScreen = false
        DispatchQueue.main.async { [weak self] in
            guard let self, self.displayedRasterRequest == request else { return }
            self.rasterHasBeenOnScreen = true
        }

        let availableWidth = bounds.width > 0 ? bounds.width : request.rasterWidth
        // Decide from the pre-swap state. An inactive 200pt default is not a
        // displayed height, so first reveal still counts as a change.
        let heightOrRevealChanged = updateDiagramHeight(
            naturalSize: naturalSize,
            availableWidth: availableWidth
        )

        // Activate and swap before any force-invalidation so a collection
        // self-size pass measures the diagram, not the code placeholder.
        diagramHeightConstraint?.isActive = true
        applyDiagramChrome(palette)
        diagramImageView.image = result.image

        codeBlockView.isHidden = true
        diagramCardView.isHidden = false
        isShowingDiagram = true
        layoutDiagramContent()
        configureDiagramAccessibility()

        invalidateIntrinsicContentSize()
        setNeedsLayout()
        superview?.setNeedsLayout()
        if invalidateHostLayout && heightOrRevealChanged {
            invalidateTimelineLayout()
        }
        #if DEBUG
        if let code = currentCode {
            Self.testHooks.didShowDiagram?(code)
        }
        #endif
    }

    @discardableResult
    private func updateDiagramHeight(
        naturalSize: CGSize,
        availableWidth: CGFloat
    ) -> Bool {
        guard availableWidth > 0, naturalSize.width > 0, naturalSize.height > 0 else {
            return false
        }

        let clampedHeight = MermaidInlinePresentation(
            naturalSize: naturalSize,
            availableWidth: availableWidth
        ).height
        let constraintIsActive = diagramHeightConstraint?.isActive == true
        let heightUnchanged = abs((diagramHeightConstraint?.constant ?? 0) - clampedHeight) <= 0.5
        // An inactive 200pt default is not a displayed height. First reveal
        // and inactive constraints are height changes even when the constant
        // already matches. Suppress only when the diagram is already on screen
        // and the active height is unchanged.
        guard !isShowingDiagram || !constraintIsActive || !heightUnchanged else {
            return false
        }
        diagramHeightConstraint?.constant = clampedHeight
        invalidateIntrinsicContentSize()
        superview?.setNeedsLayout()
        return true
    }

    private func showAsCodeFallback(code: String, palette: ThemePalette) {
        let wasShowingDiagram = isShowingDiagram

        codeBlockView.isHidden = false
        diagramCardView.isHidden = true
        diagramHeightConstraint?.isActive = false
        isShowingDiagram = false
        renderedDiagramNaturalSize = nil
        displayedRasterRequest = nil
        inFlightRasterRequest = nil
        renderTask = nil
        clearDiagramAccessibility()
        codeBlockView.apply(language: "mermaid", code: code, palette: palette, isOpen: false)

        if wasShowingDiagram {
            invalidateTimelineLayout()
        }
    }

    private func configureDiagramAccessibility() {
        isAccessibilityElement = true
        accessibilityIdentifier = "mermaid.diagram.open"
        accessibilityLabel = String(localized: "Mermaid diagram")
        accessibilityHint = String(localized: "Opens diagram full screen")
        accessibilityTraits = [.image, .button]
        // The rendered diagram is one control; its backing UIImageView must
        // not become a second VoiceOver stop.
        accessibilityElementsHidden = true
    }

    private func clearDiagramAccessibility() {
        isAccessibilityElement = false
        accessibilityIdentifier = nil
        accessibilityLabel = nil
        accessibilityHint = nil
        accessibilityTraits = []
        accessibilityElementsHidden = false
    }

    private func invalidateTimelineLayout() {
        // Diagram rasterization commonly completes after the first SwiftUI
        // sizeThatFits / collection-view self-sizing pass. Soft invalidation
        // is skipped while detached from bottom and no-ops with no collection
        // view. Force-invalidate so both surfaces adopt the rendered height.
        #if DEBUG
        debugInvalidateTimelineLayoutCount += 1
        #endif
        ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    override func accessibilityActivate() -> Bool {
        openDiagramPreview()
    }

    @objc private func handleTap() {
        _ = openDiagramPreview()
    }

    @discardableResult
    private func openDiagramPreview() -> Bool {
        guard let code = currentCode, isShowingDiagram else { return false }

        let content = FullScreenCodeContent.mermaid(content: code, filePath: nil)
        ToolTimelineRowPresentationHelpers.presentFullScreenContent(
            content,
            from: self,
            reviewCommentSelectionRouter: reviewCommentSelectionRouter,
            reviewCommentSessionId: reviewCommentSourceContext?.sessionId,
            reviewCommentSourceLabel: reviewCommentSourceContext?.sourceLabel,
            reviewCommentFilePath: reviewCommentSourceContext?.filePath,
            reviewCommentTimelineItemId: reviewCommentSourceContext?.timelineItemId
        )
        return true
    }
}

#if DEBUG
extension NativeMermaidBlockView {
    var debugIsShowingDiagramForTesting: Bool { isShowingDiagram }
    var debugRasterWidthForTesting: CGFloat? { displayedRasterRequest?.rasterWidth }
    var debugRenderCountForTesting: Int { debugRenderCount }
    var debugApplyAsDiagramCallCountForTesting: Int { debugApplyAsDiagramCallCount }
    var debugInvalidateTimelineLayoutCountForTesting: Int { debugInvalidateTimelineLayoutCount }
    var debugRenderedImageForTesting: UIImage? { diagramImageView.image }
    var debugDiagramHeightConstantForTesting: CGFloat? { diagramHeightConstraint?.constant }
    var debugDiagramHeightConstraintIsActiveForTesting: Bool {
        diagramHeightConstraint?.isActive == true
    }
    var debugDiagramImageFrameForTesting: CGRect { diagramImageView.frame }
    var debugDiagramContentSizeForTesting: CGSize { diagramScrollView.contentSize }
}
#endif

/// Runs one action after a view's width stops changing. Each `schedule`
/// restarts the wait, so a live resize (rotation, split view, Stage Manager)
/// costs one Mermaid layout at the settled width instead of one per step.
@MainActor
final class MermaidWidthSettle {
    static let delay: Duration = .milliseconds(150)

    private var task: Task<Void, Never>?

    func schedule(_ action: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.delay)
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            action()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// How a natural-size diagram sits in an inline bubble.
///
/// A diagram is read in place, so its text stays at reading size: it shows
/// at its natural size, shrinking to fit the bubble's width only down to
/// `minimumScale`, and at its full height, never cropped. One still wider
/// than the bubble scrolls sideways from its leading edge. Full screen opens
/// at the same `readingScale` and scrolls both ways; a pinch shows the whole.
struct MermaidInlinePresentation: Equatable {
    /// Diagram labels are drawn at 12 pt (0.85 of the 14 pt names), so this
    /// keeps them at about HIG's 11 pt minimum for iOS text.
    static let minimumScale: CGFloat = 0.9

    /// Natural size when the diagram fits, else shrunk to fit only down to
    /// `minimumScale`.
    static func readingScale(availableWidth: CGFloat, naturalWidth: CGFloat) -> CGFloat {
        max(minimumScale, min(1, max(availableWidth, 1) / max(naturalWidth, 1)))
    }

    let height: CGFloat
    /// The diagram in the card's content: centred when it fits, else at the
    /// leading edge of a content area as wide as it is.
    let imageFrame: CGRect
    /// The card's scrollable width: the bubble's, or the diagram's when wider.
    let contentWidth: CGFloat

    init(naturalSize: CGSize, availableWidth: CGFloat) {
        let width = max(availableWidth, 1)
        let natural = CGSize(width: max(naturalSize.width, 1), height: max(naturalSize.height, 1))
        let scale = Self.readingScale(availableWidth: width, naturalWidth: natural.width)
        let size = CGSize(width: natural.width * scale, height: natural.height * scale)
        height = max(1, size.height)
        contentWidth = max(width, size.width)
        imageFrame = CGRect(origin: CGPoint(x: max(0, (width - size.width) / 2), y: 0), size: size)
    }
}
