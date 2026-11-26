import Darwin
import ImageIO
import Network
import OSLog
import UIKit
import WebKit

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "MarkdownImage")

/// UIKit view that loads and displays an image referenced in markdown.
///
/// Supports workspace/session paths loaded through Oppi's file APIs, plus
/// explicit tap-to-load for public HTTPS markdown image URLs.
///
/// Lifecycle: apply(url:alt:fetchWorkspaceFile:) triggers an async load for
/// trusted Oppi file URLs. Direct remote URLs first show a prompt. States:
/// - loading: spinner + alt text label
/// - remote prompt: alt text + Load remote image button
/// - loaded: image view (tap to fullscreen)
/// - failed: muted placeholder label (alt text when available, otherwise `[image]`)
@MainActor
final class NativeMarkdownImageView: UIView {
    #if DEBUG
    /// Drops every fetched image and image data (`HarnessLaunchReset`).
    static func resetCachesForTesting() {
        _ = MarkdownMediaCaches.trim()
    }
    #endif

    private enum PreparedImageArtifact {
        case raster(image: UIImage, pixelSize: CGSize)
        case web(data: Data, mimeType: String, aspectRatio: CGFloat?)
        case animatedRaster(data: Data, mimeType: String, aspectRatio: CGFloat?)
    }

    private struct PreparedImageResult {
        let artifact: PreparedImageArtifact
        let filePath: String
        /// The version of the bytes it was prepared from; nil keeps it out of the caches.
        let version: FileVersion?
    }

    /// One joined operation owns fetch, metadata inspection, raster decode, or
    /// web-rendered image preparation. Every runway/display waiter receives the
    /// same artifact instead of repeating work after a joined fetch. Its
    /// result is nil when a revalidation found the held version current.
    private struct InFlightLoad {
        let id: UUID
        let task: Task<PreparedImageResult?, Error>
        var rasterPixelSize: CGSize?
        var metadataWaiters: [UUID: (CGSize) -> Void]
    }

    /// A load of `url`, or a revalidation of the version it `held`: the two
    /// never join, because only the holder can use a `304`.
    private struct InFlightKey: Hashable {
        let url: URL
        let held: FileVersion?
    }

    private static var inFlightLoads: [InFlightKey: InFlightLoad] = [:]
    #if DEBUG
    private static var debugPreparedOperationCount = 0
    static var debugRasterDecodeGateForTesting: (() async -> Void)?
    #endif

    private let spinner = UIActivityIndicatorView(style: .medium)
    private let altLabel = UILabel()
    private let imageView = UIImageView()
    private let errorLabel = UILabel()
    private let remotePromptStack = UIStackView()
    private let remotePromptLabel = UILabel()
    private let remoteLoadButton = UIButton(type: .system)

    /// Web view for SVG. GIF and APNG play on the image view.
    /// Created lazily so raster-only messages do not pay for WKWebView.
    private var svgWebView: ReviewCommentWKWebView?
    private var svgTapOverlay: UIControl?
    private let svgHTMLTracker = HTMLContentTracker()
    private var svgPreviewData: Data?
    private var svgPreviewMimeType: String?
    private var animatedRasterData: Data?
    private var animatedRasterMimeType: String?
    private let animatedRasterPlayback = InlineAnimatedRasterPlayback()

    private struct RequestIdentity: Equatable {
        let url: URL
        let displayWidth: CGFloat?
        let displaySize: MarkdownEmbedSize?
        let preparationScope: ChatTimelinePreparationRunway.Scope?
        let preparationItemID: String?
        let preparationTarget: ChatTimelinePreparationRunway.ImageTarget?
    }

    private var currentURL: URL?
    private var currentRequestIdentity: RequestIdentity?
    private var currentAltText = ""
    private var preferredDisplayWidth: CGFloat?
    /// The size the Markdown asks for (`![[pic.png|300]]`): the picture draws
    /// no larger, from the leading edge. Nil fills the width.
    private var displaySize: MarkdownEmbedSize?
    /// The box the picture and an SVG draw in: the full width, or a sized
    /// width from the leading edge.
    private let mediaGuide = UILayoutGuide()
    private lazy var mediaFullWidth = mediaGuide.trailingAnchor.constraint(equalTo: trailingAnchor)
    private lazy var mediaSizedWidth = mediaGuide.widthAnchor.constraint(equalToConstant: 0)
    private var preparesForDisplay = true
    private var pendingRemoteLoad: PendingImageLoad?
    private var loadTask: Task<Void, Never>?
    private var timelinePreparationWaiterID: UUID?
    private let visiblePreparationDemandID = UUID()
    private var currentPreparationContext: TimelineImagePreparationContext?
    private var usesCanonicalLoadingForCurrentRequest = false
    /// The cached version this view last asked the server about (`revalidate`).
    private var revalidatedVersion: FileVersion?

    typealias ImageLoaders = ChatTimelinePreparationRunway.ImageLoaders
    typealias FetchWorkspaceFile = MarkdownResourceAccess.FetchWorkspaceFile
    typealias FetchSessionFile = MarkdownResourceAccess.FetchSessionFile
    typealias FetchHostFile = MarkdownResourceAccess.FetchHostFile
    typealias FetchRemoteImage = (_ url: URL, _ held: FileVersion?) async throws -> FileRead

    var fetchRemoteImage: FetchRemoteImage = { url, held in
        try await RemoteMarkdownImageFetcher.fetch(url, holding: held)
    }

    /// Whether `.loadableRemote` images load without the tap prompt
    /// (Settings > Privacy & Security > Load Remote Images).
    var loadsRemoteImagesAutomatically: () -> Bool = { AppPreferences.RemoteImages.isEnabled }
    private var remoteImagesObserver: NSObjectProtocol?

    /// Reader hosts use this to reserve the final item height and keep the
    /// viewport still. When set, async size changes do not invalidate the
    /// enclosing collection layout themselves.
    var onDisplayHeightChange: ((CGFloat) -> Void)?

    /// Reader render-ahead uses this distinct signal to commit geometry only
    /// after internal raster metadata/decode or SVG viewBox preparation has
    /// completed. Loading-placeholder changes are intentionally excluded.
    var onPreparedGeometry: ((CGFloat) -> Void)?
    #if DEBUG
    /// Height published from pixel metadata before the bitmap decode finishes.
    private(set) var debugPixelReservedHeightForTesting: CGFloat?
    #endif

    private struct PendingImageLoad {
        let url: URL
        let alt: String
        let fetchWorkspaceFile: FetchWorkspaceFile?
        let fetchSessionFile: FetchSessionFile?
        let fetchHostFile: FetchHostFile?
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
        // Views already on screen pick up the switch: a pending prompt loads.
        remoteImagesObserver = NotificationCenter.default.addObserver(
            forName: AppPreferences.RemoteImages.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadPendingRemoteImageIfAllowed() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        MainActor.assumeIsolated {
            if let remoteImagesObserver {
                NotificationCenter.default.removeObserver(remoteImagesObserver)
            }
            cancelPreparationDemand()
        }
    }

    /// Active height constraint — managed explicitly so we can swap between
    /// loading placeholder, loaded aspect-fit media, and error states.
    private var heightConstraint: NSLayoutConstraint?

    /// Height over width of the media on screen, once any size is known: from
    /// the fetched bytes' pixel size before the decode finishes, then the
    /// decoded image. Kept so the height can be fitted again at another width
    /// without another load.
    private var sourceHeightToWidthRatio: CGFloat?
    /// The width `heightConstraint` currently fits. A laid-out width that
    /// differs (a pane opened, a rotation, the row reconfigured narrower)
    /// means the height is stale and the image is drawn letterboxed in a row
    /// that is too tall, so `layoutSubviews` fits it again.
    private var fittedWidth: CGFloat?
    /// One refit is queued off the current layout pass.
    private var refitScheduled = false

    /// Placeholder height shown while loading. Ensures the view is visible
    /// in the stack view during async fetches (workspace or URLSession).
    private static let loadingPlaceholderHeight = ImageViewportSizing.defaultPlaceholderHeight

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        layer.cornerRadius = 8
        clipsToBounds = true
        backgroundColor = ThemeRuntimeState.currentPalette().bgHighlight

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.hidesWhenStopped = true

        altLabel.translatesAutoresizingMaskIntoConstraints = false
        altLabel.font = .preferredFont(forTextStyle: .caption1)
        altLabel.textAlignment = .center
        altLabel.numberOfLines = 2

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFit
        imageView.isHidden = true
        imageView.isUserInteractionEnabled = true

        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.font = .preferredFont(forTextStyle: .caption1)
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 2
        errorLabel.isHidden = true

        remotePromptStack.translatesAutoresizingMaskIntoConstraints = false
        remotePromptStack.axis = .vertical
        remotePromptStack.alignment = .center
        remotePromptStack.spacing = 8
        remotePromptStack.isHidden = true

        remotePromptLabel.translatesAutoresizingMaskIntoConstraints = false
        remotePromptLabel.font = .preferredFont(forTextStyle: .caption1)
        remotePromptLabel.textAlignment = .center
        remotePromptLabel.numberOfLines = 2

        var buttonConfig = UIButton.Configuration.bordered()
        buttonConfig.title = "Load remote image"
        buttonConfig.image = UIImage(systemName: "arrow.down.circle")
        buttonConfig.imagePadding = 6
        remoteLoadButton.configuration = buttonConfig
        remoteLoadButton.addTarget(self, action: #selector(handleRemoteLoadTap), for: .touchUpInside)

        remotePromptStack.addArrangedSubview(remotePromptLabel)
        remotePromptStack.addArrangedSubview(remoteLoadButton)

        addLayoutGuide(mediaGuide)
        addSubview(imageView)
        addSubview(spinner)
        addSubview(altLabel)
        addSubview(errorLabel)
        addSubview(remotePromptStack)

        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        imageView.addGestureRecognizer(tapGesture)

        // SVG web view constraints are deferred until the view is lazily created.
        // See ensureSVGWebView().

        // Start with loading placeholder height so stack view allocates space.
        let hc = heightAnchor.constraint(equalToConstant: Self.loadingPlaceholderHeight)
        heightConstraint = hc

        NSLayoutConstraint.activate([
            hc,
            mediaFullWidth,
            mediaGuide.topAnchor.constraint(equalTo: topAnchor),
            mediaGuide.leadingAnchor.constraint(equalTo: leadingAnchor),
            mediaGuide.bottomAnchor.constraint(equalTo: bottomAnchor),
            mediaGuide.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),

            // Loading state: spinner + alt
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -14),

            altLabel.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 6),
            altLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            altLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            // Image view fills the media box
            imageView.topAnchor.constraint(equalTo: mediaGuide.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: mediaGuide.bottomAnchor),

            // Error label centered
            errorLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            errorLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            errorLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            // Remote images require an explicit tap before network fetch.
            remotePromptStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            remotePromptStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            remotePromptStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
            remotePromptStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
        ])
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            svgHTMLTracker.markNotReady()
            // Detach can drop the WKWebView bitmap without a process-termination
            // callback. Force the same reload that callback uses when we return.
            svgHTMLTracker.markProcessTerminated()
            animatedRasterPlayback.stop()
            return
        }
        if preparesForDisplay {
            activatePreparedDisplay()
        }
        if let data = animatedRasterData {
            animatedRasterPlayback.start(data: data, imageView: imageView, maxPixelSize: 1_600)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if preparesForDisplay {
            activatePreparedDisplay()
        }
        scheduleRefitIfWidthChanged()
    }

    /// The row lays this picture out at a width its height was not fitted for
    /// (a pane opened beside the chat, a rotation, the row reconfigured
    /// narrower). Fit it again from the known aspect ratio, off this layout
    /// pass: a height set inside the pass is one the collection view has
    /// already measured the row for, and the row would keep the width before's
    /// height until it left the screen. A decode finishing between passes
    /// re-measures the row, and so does this.
    private func scheduleRefitIfWidthChanged() {
        guard sourceHeightToWidthRatio != nil, bounds.width > 1,
              abs(bounds.width - (fittedWidth ?? 0)) > 0.5,
              !refitScheduled else { return }
        refitScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refitScheduled = false
            guard let ratio = self.sourceHeightToWidthRatio, self.bounds.width > 1,
                  abs(self.bounds.width - (self.fittedWidth ?? 0)) > 0.5 else { return }
            self.applyFittedDisplayHeight(width: 1, height: ratio)
        }
    }

    func apply(
        url: URL,
        alt: String,
        fetchWorkspaceFile: FetchWorkspaceFile?,
        fetchSessionFile: FetchSessionFile?,
        fetchHostFile: FetchHostFile? = nil,
        displaySize: MarkdownEmbedSize? = nil,
        renderingMode: ContentRenderingMode = .live,
        preferredDisplayWidth: CGFloat? = nil,
        preparesForDisplay: Bool = true,
        resourcePressure: StreamingRenderPolicy.ResourcePressure = .nominal,
        preparationContext: TimelineImagePreparationContext? = nil
    ) {
        let canonicalWidth = preferredDisplayWidth.flatMap {
            $0.isFinite && $0 > 0 ? $0 : nil
        }
        let identity = RequestIdentity(
            url: url,
            displayWidth: canonicalWidth,
            displaySize: displaySize,
            preparationScope: preparationContext?.scope,
            preparationItemID: preparationContext?.itemID,
            preparationTarget: preparationContext?.target
        )
        currentAltText = alt
        let rasterDecision: StreamingRenderPolicy.DecorativeDecision
        if renderingMode == .live {
            rasterDecision = StreamingRenderPolicy.decision(
                for: .rasterImage,
                pressure: resourcePressure,
                consumer: .visible
            )
        } else {
            rasterDecision = .allow
        }
        let allowsCanonicalLoad = rasterDecision == .allow || rasterDecision == .deferToPlain
        let alreadyVisible = imageView.image != nil || svgPreviewData != nil
        if renderingMode == .live, alreadyVisible, !allowsCanonicalLoad {
            self.preparesForDisplay = self.preparesForDisplay || preparesForDisplay
            if self.preparesForDisplay { activatePreparedDisplay() }
            return
        }
        if identity == currentRequestIdentity {
            self.preparesForDisplay = self.preparesForDisplay || preparesForDisplay
            if usesCanonicalLoadingForCurrentRequest {
                if allowsCanonicalLoad {
                    refreshLoadedAccessibilityIfNeeded()
                    if self.preparesForDisplay { activatePreparedDisplay() }
                    return
                }
                usesCanonicalLoadingForCurrentRequest = false
                showExportPlaceholder(alt: alt)
                return
            }
            currentPreparationContext = preparationContext
            if consumeTimelinePreparationIfAvailable(
                context: preparationContext,
                url: url,
                alt: alt
            ) {
                return
            }
            if !allowsCanonicalLoad {
                showExportPlaceholder(alt: alt)
                return
            }
            usesCanonicalLoadingForCurrentRequest = true
        } else {
            cancelPreparationDemand()
            currentRequestIdentity = identity
            currentURL = url
            revalidatedVersion = nil
            sourceHeightToWidthRatio = nil
            fittedWidth = nil
            refitScheduled = false
            self.preferredDisplayWidth = canonicalWidth
            self.displaySize = displaySize
            setMediaWidth(nil)
            self.preparesForDisplay = preparesForDisplay
            currentPreparationContext = preparationContext
            usesCanonicalLoadingForCurrentRequest = false
            svgPreviewData = nil
            svgPreviewMimeType = nil
            animatedRasterData = nil
            animatedRasterMimeType = nil
            animatedRasterPlayback.stop()
            svgHTMLTracker.resetLoadedContent()
            #if DEBUG
            debugPixelReservedHeightForTesting = nil
            #endif

            loadTask?.cancel()
            timelinePreparationWaiterID = nil

            if consumeTimelinePreparationIfAvailable(
                context: preparationContext,
                url: url,
                alt: alt
            ) {
                return
            }
            if !allowsCanonicalLoad {
                showExportPlaceholder(alt: alt)
                return
            }
            usesCanonicalLoadingForCurrentRequest = true
        }

        // Export mode: show alt text immediately. The snapshot happens right
        // after layout with no file providers and no network, so a cached
        // picture could not be asked about first: it may be a version the file
        // no longer holds, and an export never shows one. Alt text is honest.
        if renderingMode == .export {
            showExportPlaceholder(alt: alt)
            return
        }

        // Check synchronous cache first — works for markdown surfaces that do
        // not use the timeline's destination-size broker. A cached picture is
        // the version last read, so the file is asked again (`revalidate`).
        if let version = FileVersionIndex.shared.version(for: url.absoluteString),
           let artifact = Self.cachedArtifact(for: version, filePath: url.path) {
            presentPreparedImage(artifact, version: version)
            revalidate(
                url: url,
                alt: alt,
                held: version,
                loaders: ImageLoaders(
                    fetchWorkspaceFile: fetchWorkspaceFile,
                    fetchSessionFile: fetchSessionFile,
                    fetchHostFile: fetchHostFile
                )
            )
            return
        }

        switch renderingMode {
        case .export:
            showExportPlaceholder(alt: alt)

        case .live, .staticReader:
            switch RemoteMarkdownImagePolicy.decision(for: url) {
            case .internalImageURL, .unsupported:
                startImageLoad(
                    url: url,
                    alt: alt,
                    fetchWorkspaceFile: fetchWorkspaceFile,
                    fetchSessionFile: fetchSessionFile,
                    fetchHostFile: fetchHostFile
                )
            case .loadableRemote:
                pendingRemoteLoad = PendingImageLoad(
                    url: url,
                    alt: alt,
                    fetchWorkspaceFile: fetchWorkspaceFile,
                    fetchSessionFile: fetchSessionFile,
                    fetchHostFile: fetchHostFile
                )
                if loadsRemoteImagesAutomatically() {
                    handleRemoteLoadTap()
                } else {
                    showRemoteLoadPrompt(alt: alt)
                }
            case .blockedRemote:
                pendingRemoteLoad = nil
                showBlockedRemoteState(alt: alt)
            }
        }
    }

    func cancelPreparationDemand() {
        guard let currentURL, let currentPreparationContext else { return }
        currentPreparationContext.cancel(
            url: currentURL,
            visibleDemandID: visiblePreparationDemandID
        )
        self.currentPreparationContext = nil
    }

    private func consumeTimelinePreparationIfAvailable(
        context: TimelineImagePreparationContext?,
        url: URL,
        alt: String
    ) -> Bool {
        guard let context,
              RemoteMarkdownImagePolicy.decision(for: url) == .internalImageURL else {
            return false
        }
        if let prepared = context.preparedImage(for: url) {
            showPreparedTimelineRaster(prepared)
            if let version = prepared.version {
                revalidatePrepared(url: url, alt: alt, held: version, context: context)
            }
            return true
        }

        switch context.request(url: url, visibleDemandID: visiblePreparationDemandID) {
        case .ready:
            guard let prepared = context.preparedImage(for: url) else { return false }
            showPreparedTimelineRaster(prepared)
            if let version = prepared.version {
                revalidatePrepared(url: url, alt: alt, held: version, context: context)
            }
        case .inFlight:
            showLoadingState(alt: alt)
            startTimelinePreparationWaiterIfNeeded(url: url, alt: alt, context: context)
        case .neverRequested:
            currentPreparationContext = nil
            return false
        }
        return true
    }

    private func startTimelinePreparationWaiterIfNeeded(
        url: URL,
        alt: String,
        context: TimelineImagePreparationContext
    ) {
        // A finished Task is not cancelled. Skip only while a waiter for
        // this view is actually running so a later `.inFlight` can start again.
        if timelinePreparationWaiterID != nil {
            return
        }
        let waiterID = UUID()
        timelinePreparationWaiterID = waiterID
        loadTask = Task { [weak self] in
            let artifact = await context.waitForPreparedImage(for: url)
            guard let self else { return }
            let stillCurrent = self.timelinePreparationWaiterID == waiterID
            if stillCurrent {
                self.timelinePreparationWaiterID = nil
            }
            guard stillCurrent, !Task.isCancelled, self.currentURL == url else { return }
            if let artifact {
                self.showPreparedTimelineRaster(artifact)
                return
            }
            await self.loadImage(url: url, alt: alt, held: nil, loaders: context.loaders)
        }
    }

    /// `revalidate` for a picture the runway prepared: new bytes are prepared
    /// and cached by the runway, so the row's next apply shows them from there
    /// instead of a loading placeholder and a second download.
    private func revalidatePrepared(
        url: URL,
        alt: String,
        held: FileVersion,
        context: TimelineImagePreparationContext
    ) {
        guard revalidatedVersion != held else { return }
        revalidatedVersion = held
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            do {
                let answer = try await context.revalidate(url: url, holding: held)
                guard let self, !Task.isCancelled, self.currentURL == url else { return }
                switch answer {
                case .unchanged:
                    return
                case .prepared(let fresh):
                    // Just read: the next apply need not ask about it again.
                    self.revalidatedVersion = fresh.version
                    self.showPreparedTimelineRaster(fresh)
                case .notPreparable:
                    await self.loadImage(url: url, alt: alt, held: nil, loaders: context.loaders)
                }
            } catch {
                guard let self, !Task.isCancelled, self.currentURL == url,
                      WorkspaceWikiLinkFileLookupPolicy.isDeterministicAbsence(error) else { return }
                self.showErrorState(alt: alt, error: error)
            }
        }
    }

    /// Asks for the file behind a picture shown from a cache, holding the
    /// version it was read at: a `304` keeps it, new bytes replace it, and a
    /// file that is gone shows the failed state. A transient failure keeps it.
    private func revalidate(url: URL, alt: String, held: FileVersion, loaders: ImageLoaders) {
        if RemoteMarkdownImagePolicy.decision(for: url) == .loadableRemote, !loadsRemoteImagesAutomatically() {
            // Asking a remote host again is a request the owner did not allow.
            return
        }
        // Once per version this view shows: a row reconfigured with the same
        // request is not a new appearance.
        guard revalidatedVersion != held else { return }
        revalidatedVersion = held
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.loadImage(url: url, alt: alt, held: held, loaders: loaders)
        }
    }

    private func showPreparedTimelineRaster(_ prepared: TimelinePreparedRasterImage) {
        applyFittedDisplayHeight(
            width: prepared.sourcePixelSize.width,
            height: prepared.sourcePixelSize.height
        )
        imageView.image = prepared.image
        showLoadedState(image: prepared.image)
    }

    private func startImageLoad(
        url: URL,
        alt: String,
        fetchWorkspaceFile: FetchWorkspaceFile?,
        fetchSessionFile: FetchSessionFile?,
        fetchHostFile: FetchHostFile?
    ) {
        pendingRemoteLoad = nil
        showLoadingState(alt: alt)
        let loaders = ImageLoaders(
            fetchWorkspaceFile: fetchWorkspaceFile,
            fetchSessionFile: fetchSessionFile,
            fetchHostFile: fetchHostFile
        )
        loadTask = Task { [weak self] in
            await self?.loadImage(url: url, alt: alt, held: nil, loaders: loaders)
        }
    }

    private func loadPendingRemoteImageIfAllowed() {
        // A reused view can still hold a stale pending load; only the current URL counts.
        guard let pending = pendingRemoteLoad, pending.url == currentURL,
              loadsRemoteImagesAutomatically() else { return }
        handleRemoteLoadTap()
    }

    @objc private func handleRemoteLoadTap() {
        guard let pending = pendingRemoteLoad else { return }
        loadTask?.cancel()
        startImageLoad(
            url: pending.url,
            alt: pending.alt,
            fetchWorkspaceFile: pending.fetchWorkspaceFile,
            fetchSessionFile: pending.fetchSessionFile,
            fetchHostFile: pending.fetchHostFile
        )
    }

    private enum JoinedLoadError: LocalizedError {
        case unavailable

        var errorDescription: String? { "No permitted image loader is available" }
    }

    /// Loads `url`'s picture and shows it. With `held`, the picture on screen
    /// is that version: an unchanged file leaves it, a failure that is not a
    /// missing file keeps it.
    private func loadImage(url: URL, alt: String, held: FileVersion?, loaders: ImageLoaders) async {
        do {
            let prepared = try await joinedPreparedImage(
                url: url,
                held: held,
                loaders: loaders,
                onRasterMetadata: { [weak self] pixelSize in
                    // A revalidation keeps the picture's height until it replaces it.
                    guard held == nil else { return }
                    self?.publishChatRasterMetadataIfNeeded(pixelSize)
                }
            )
            guard !Task.isCancelled, currentURL == url, let prepared else { return }
            presentPreparedImage(prepared.artifact, version: prepared.version)
        } catch {
            guard !Task.isCancelled, currentURL == url else { return }
            if held != nil, !WorkspaceWikiLinkFileLookupPolicy.isDeterministicAbsence(error) { return }
            logger.error("Markdown image load failed: \(error.localizedDescription) url=\(url.absoluteString)")
            if RemoteMarkdownImagePolicy.decision(for: url) == .blockedRemote {
                showBlockedRemoteState(alt: alt)
            } else {
                showErrorState(alt: alt, error: error)
            }
        }
    }

    /// Reads `url` through the loader its kind names, holding `held` when the
    /// caller shows that version, and records the version it finds.
    static func readImage(
        url: URL,
        held: FileVersion?,
        loaders: ImageLoaders,
        remoteFetch: FetchRemoteImage?
    ) async throws -> (read: FileRead, filePath: String) {
        let read: FileRead
        let filePath: String
        if let components = SessionFileURL.parse(url), let fetch = loaders.fetchSessionFile {
            read = try await fetch(components.workspaceID, components.sessionID, components.filePath, held)
            filePath = components.filePath
        } else if let components = WorkspaceFileURL.parse(url), let fetch = loaders.fetchWorkspaceFile {
            read = try await fetch(components.workspaceID, components.filePath, held)
            filePath = components.filePath
        } else if let hostPath = HostFileURL.parse(url), let fetch = loaders.fetchHostFile {
            read = try await fetch(hostPath, held)
            filePath = hostPath
        } else {
            guard let remoteFetch, RemoteMarkdownImagePolicy.decision(for: url) == .loadableRemote else {
                throw JoinedLoadError.unavailable
            }
            read = try await remoteFetch(url, held)
            filePath = url.path
        }
        FileVersionIndex.shared.record(read.version, for: url.absoluteString)
        return (read, filePath)
    }

    private func joinedPreparedImage(
        url: URL,
        held: FileVersion?,
        loaders: ImageLoaders,
        onRasterMetadata: @escaping (CGSize) -> Void
    ) async throws -> PreparedImageResult? {
        let key = InFlightKey(url: url, held: held)
        let waiterID = UUID()
        if var existing = Self.inFlightLoads[key] {
            if let pixelSize = existing.rasterPixelSize {
                onRasterMetadata(pixelSize)
            } else {
                existing.metadataWaiters[waiterID] = onRasterMetadata
                Self.inFlightLoads[key] = existing
            }
            return try await existing.task.value
        }

        let id = UUID()
        let remoteFetch = fetchRemoteImage
        let task = Task { @MainActor () throws -> PreparedImageResult? in
            let fetched = try await Self.readImage(url: url, held: held, loaders: loaders, remoteFetch: remoteFetch)
            guard case .modified(let data, let version) = fetched.read else { return nil }
            let filePath = fetched.filePath

            #if DEBUG
            Self.debugPreparedOperationCount += 1
            #endif
            if let artifact = Self.preparedWebArtifact(data: data, filePath: filePath) {
                return PreparedImageResult(artifact: artifact, filePath: filePath, version: version)
            }
            if let artifact = Self.preparedAnimatedRasterArtifact(data: data, filePath: filePath) {
                return PreparedImageResult(artifact: artifact, filePath: filePath, version: version)
            }
            let pixelSize = Self.pixelSize(of: data)
            if let pixelSize {
                Self.publishRasterMetadata(pixelSize, for: key, operationID: id)
            }
            guard let image = await Self.decodeRasterImage(data: data) else {
                logger.error("Fetched file is not a valid image: \(filePath) (\(data.count) bytes)")
                throw JoinedLoadError.unavailable
            }
            return PreparedImageResult(
                artifact: .raster(image: image, pixelSize: pixelSize ?? image.size),
                filePath: filePath,
                version: version
            )
        }
        Self.inFlightLoads[key] = InFlightLoad(
            id: id,
            task: task,
            rasterPixelSize: nil,
            metadataWaiters: [waiterID: onRasterMetadata]
        )

        do {
            let result = try await task.value
            if Self.inFlightLoads[key]?.id == id {
                Self.inFlightLoads.removeValue(forKey: key)
            }
            return result
        } catch {
            if Self.inFlightLoads[key]?.id == id {
                Self.inFlightLoads.removeValue(forKey: key)
            }
            throw error
        }
    }

    private static func publishRasterMetadata(
        _ pixelSize: CGSize,
        for key: InFlightKey,
        operationID: UUID
    ) {
        guard var load = inFlightLoads[key], load.id == operationID else { return }
        load.rasterPixelSize = pixelSize
        let waiters = load.metadataWaiters.values
        load.metadataWaiters.removeAll(keepingCapacity: false)
        inFlightLoads[key] = load
        for waiter in waiters {
            waiter(pixelSize)
        }
    }

    private static func decodeRasterImage(data: Data) async -> UIImage? {
        #if DEBUG
        if let debugRasterDecodeGateForTesting {
            await debugRasterDecodeGateForTesting()
        }
        #endif
        return await Task.detached(priority: .userInitiated) {
            ImageMediaInspector.downsampledImage(data: data, maxPixelSize: 1_600)
        }.value
    }

    private static func preparedWebArtifact(
        data: Data,
        filePath: String
    ) -> PreparedImageArtifact? {
        let pathMimeType = MediaMimeType.imageMimeType(
            forPathExtension: (filePath as NSString).pathExtension
        )
        let inspection = ImageMediaInspector.inspect(data: data, mimeType: pathMimeType)
        guard inspection.prefersWebRenderer else { return nil }
        let mimeType = MediaMimeType.safeImageMimeType(
            inspection.normalizedMimeType,
            fallback: "image/svg+xml"
        )
        return .web(
            data: data,
            mimeType: mimeType,
            aspectRatio: inspection.aspectRatio
                ?? MediaMimeType.extractSVGViewBoxAspectRatio(data)
        )
    }

    private static func preparedAnimatedRasterArtifact(
        data: Data,
        filePath: String
    ) -> PreparedImageArtifact? {
        let pathMimeType = MediaMimeType.imageMimeType(
            forPathExtension: (filePath as NSString).pathExtension
        )
        let inspection = ImageMediaInspector.inspect(data: data, mimeType: pathMimeType)
        guard inspection.isAnimated, !inspection.prefersWebRenderer else { return nil }
        let mimeType = MediaMimeType.safeImageMimeType(
            inspection.normalizedMimeType,
            fallback: "image/gif"
        )
        return .animatedRaster(
            data: data,
            mimeType: mimeType,
            aspectRatio: inspection.aspectRatio
        )
    }

    /// Timeline rows preserve their historical async reflow behavior by using
    /// cheap ImageIO dimensions as soon as fetch completes. Reader probes have
    /// `onPreparedGeometry` installed and wait for the joined decode artifact
    /// before committing durable geometry.
    private func publishChatRasterMetadataIfNeeded(_ pixelSize: CGSize) {
        guard onPreparedGeometry == nil else { return }
        applyFittedDisplayHeight(width: pixelSize.width, height: pixelSize.height)
        #if DEBUG
        debugPixelReservedHeightForTesting = heightConstraint?.constant
        #endif
    }

    /// The picture a cache holds for `version`, ready to present.
    private static func cachedArtifact(for version: FileVersion, filePath: String) -> PreparedImageArtifact? {
        if let data = MarkdownMediaCaches.cachedImageData(.animatedRaster, for: version),
           let artifact = preparedAnimatedRasterArtifact(data: data, filePath: filePath) {
            return artifact
        }
        if let image = MarkdownMediaCaches.cachedRaster(for: version) {
            return .raster(image: image, pixelSize: image.size)
        }
        if let data = MarkdownMediaCaches.cachedImageData(.svg, for: version) {
            return preparedWebArtifact(data: data, filePath: filePath)
        }
        return nil
    }

    /// Shows a picture and, when its bytes have a version, caches it under that version.
    private func presentPreparedImage(_ artifact: PreparedImageArtifact, version: FileVersion?) {
        switch artifact {
        case .raster(let image, let pixelSize):
            if let version { MarkdownMediaCaches.cacheRaster(image, for: version) }
            applyFittedDisplayHeight(width: pixelSize.width, height: pixelSize.height)
            #if DEBUG
            debugPixelReservedHeightForTesting = heightConstraint?.constant
            #endif
            showLoadedState(image: image)
        case .web(let data, let mimeType, let aspectRatio):
            if let version { MarkdownMediaCaches.cacheImageData(data, kind: .svg, for: version) }
            showSVGLoadedState(
                data: data,
                mimeType: mimeType,
                aspectRatio: aspectRatio
            )
        case .animatedRaster(let data, let mimeType, let aspectRatio):
            if let version { MarkdownMediaCaches.cacheImageData(data, kind: .animatedRaster, for: version) }
            showAnimatedRasterState(
                data: data,
                mimeType: mimeType,
                aspectRatio: aspectRatio
            )
        }
    }

    private static func pixelSize(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else { return nil }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?,
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            return nil
        }
        let size = CGSize(width: width.doubleValue, height: height.doubleValue)
        guard size.width > 0, size.height > 0 else { return nil }
        return size
    }

    private func applyFittedDisplayHeight(width: CGFloat, height: CGFloat) {
        let heightToWidthRatio = ImageViewportSizing.validatedHeightToWidthRatio(
            width: width,
            height: height
        ) ?? 1
        sourceHeightToWidthRatio = heightToWidthRatio
        // The width this view is laid out at is the one the picture is drawn
        // in. Before its first layout (a cell configured off screen) the row's
        // prepared width stands in, and `layoutSubviews` fits again once the
        // real one is known.
        let displayWidth = bounds.width > 1
            ? bounds.width
            : (preferredDisplayWidth
                ?? ((superview?.bounds.width).flatMap { $0 > 0 ? $0 : nil } ?? 360))
        fittedWidth = displayWidth
        let displayHeight = ImageViewportSizing.fittedHeight(
            forWidth: displayWidth,
            heightToWidthRatio: heightToWidthRatio,
            surface: .inlineProse,
            screenHeight: window?.bounds.height
        )
        guard let displaySize else {
            setMediaWidth(nil)
            setDisplayHeight(max(displayHeight, Self.loadingPlaceholderHeight))
            return
        }
        // A sized picture keeps its own proportions, inside the asked-for box,
        // the width there is, and the height a full-width one may take.
        var width = min(displayWidth, CGFloat(displaySize.width))
        if let height = displaySize.height { width = min(width, CGFloat(height) / heightToWidthRatio) }
        let maximumHeight = min(displayHeight, displayWidth * heightToWidthRatio)
        width = max(1, min(width, maximumHeight / heightToWidthRatio))
        setMediaWidth(width)
        setDisplayHeight(width * heightToWidthRatio)
    }

    /// Draws the picture `width` points wide from the leading edge, or across
    /// the full width when nil.
    private func setMediaWidth(_ width: CGFloat?) {
        mediaSizedWidth.constant = width ?? 0
        if width == nil { mediaSizedWidth.isActive = false }
        mediaFullWidth.isActive = width == nil
        mediaSizedWidth.isActive = width != nil
        imageView.layer.cornerRadius = width == nil ? 0 : layer.cornerRadius
        imageView.clipsToBounds = width != nil
    }

    private func setDisplayHeight(_ height: CGFloat) {
        let next = max(1, height)
        guard abs((heightConstraint?.constant ?? 0) - next) > 0.5 else { return }
        heightConstraint?.constant = next
        invalidateIntrinsicContentSize()
        superview?.setNeedsLayout()
        publishDisplayHeightChange()
    }

    private func publishDisplayHeightChange() {
        if let onDisplayHeightChange {
            onDisplayHeightChange(heightConstraint?.constant ?? 0)
            return
        }
        invalidateTimelineLayout()
    }

    private func normalizedAltText(_ alt: String) -> String? {
        let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func bracketedFallbackText(for alt: String) -> String {
        guard let alt = normalizedAltText(alt) else { return "[image]" }
        return "[\(alt)]"
    }

    private func configureLoadedAccessibility() {
        isAccessibilityElement = true
        accessibilityIdentifier = "markdown-image.open"
        accessibilityLabel = normalizedAltText(currentAltText) ?? String(localized: "Image")
        accessibilityHint = String(localized: "Opens image full screen")
        accessibilityTraits = [.image, .button]
        // The container owns the rendered media semantics. WebKit, the tap
        // overlay, and UIImageView must not become duplicate VoiceOver stops.
        accessibilityElementsHidden = true
    }

    private func clearLoadedAccessibility() {
        isAccessibilityElement = false
        accessibilityIdentifier = nil
        accessibilityLabel = nil
        accessibilityHint = nil
        accessibilityTraits = []
        accessibilityElementsHidden = false
    }

    private func refreshLoadedAccessibilityIfNeeded() {
        let rasterIsVisible = !imageView.isHidden && imageView.image != nil
        let svgIsVisible = svgTapOverlay.map { !$0.isHidden } ?? false
        if rasterIsVisible || svgIsVisible {
            configureLoadedAccessibility()
        }
    }

    private func hideRemotePrompt() {
        remotePromptStack.isHidden = true
    }

    /// Export mode: show alt text in a styled box. No spinner, no async load.
    /// If the image was previously viewed, the cache check above already
    /// handled it. This path is for uncached images only.
    private func showExportPlaceholder(alt: String) {
        clearLoadedAccessibility()
        let palette = ThemeRuntimeState.currentPalette()
        let placeholderText = normalizedAltText(alt) ?? "[image]"
        backgroundColor = palette.ui.bgHighlight
        altLabel.textColor = palette.ui.comment
        altLabel.text = placeholderText

        setDisplayHeight(placeholderText == "[image]" ? 30 : 40)
        isHidden = false

        spinner.stopAnimating()
        altLabel.isHidden = false
        imageView.isHidden = true
        errorLabel.isHidden = true
        hideRemotePrompt()
        svgWebView?.isHidden = true
        svgTapOverlay?.isHidden = true
    }

    private func showRemoteLoadPrompt(alt: String) {
        clearLoadedAccessibility()
        let palette = ThemeRuntimeState.currentPalette()
        let normalizedAlt = normalizedAltText(alt)
        backgroundColor = palette.ui.bgHighlight
        remotePromptLabel.textColor = palette.ui.comment
        remotePromptLabel.text = normalizedAlt.map { "Remote image: \($0)" } ?? "Remote image"
        setDisplayHeight(Self.loadingPlaceholderHeight)
        isHidden = false

        spinner.stopAnimating()
        altLabel.isHidden = true
        imageView.isHidden = true
        errorLabel.isHidden = true
        svgWebView?.isHidden = true
        svgTapOverlay?.isHidden = true
        remotePromptStack.isHidden = false
    }

    private func showLoadingState(alt: String) {
        clearLoadedAccessibility()
        let palette = ThemeRuntimeState.currentPalette()
        let normalizedAlt = normalizedAltText(alt)
        backgroundColor = palette.ui.bgHighlight
        spinner.color = palette.ui.comment
        altLabel.textColor = palette.ui.comment
        altLabel.text = normalizedAlt

        // Ensure loading placeholder height is active.
        setDisplayHeight(Self.loadingPlaceholderHeight)
        isHidden = false

        spinner.startAnimating()
        altLabel.isHidden = normalizedAlt == nil
        imageView.isHidden = true
        errorLabel.isHidden = true
        hideRemotePrompt()
        svgWebView?.isHidden = true
        svgTapOverlay?.isHidden = true
        animatedRasterPlayback.stop()
    }

    private func showLoadedState(image: UIImage) {
        spinner.stopAnimating()
        altLabel.isHidden = true
        errorLabel.isHidden = true
        hideRemotePrompt()
        svgWebView?.isHidden = true
        svgTapOverlay?.isHidden = true

        applyFittedDisplayHeight(width: image.size.width, height: image.size.height)

        animatedRasterData = nil
        animatedRasterMimeType = nil
        animatedRasterPlayback.stop()
        imageView.image = image
        imageView.isHidden = false
        backgroundColor = .clear
        configureLoadedAccessibility()
        publishPreparedGeometry()
    }

    private func showAnimatedRasterState(
        data: Data,
        mimeType: String,
        aspectRatio: CGFloat?
    ) {
        spinner.stopAnimating()
        altLabel.isHidden = true
        errorLabel.isHidden = true
        hideRemotePrompt()
        svgWebView?.isHidden = true
        svgTapOverlay?.isHidden = true
        svgPreviewData = nil
        svgPreviewMimeType = nil

        animatedRasterData = data
        animatedRasterMimeType = mimeType
        if let aspectRatio, aspectRatio > 0 {
            applyFittedDisplayHeight(width: 1, height: 1 / aspectRatio)
        } else if let pixelSize = Self.pixelSize(of: data) {
            applyFittedDisplayHeight(width: pixelSize.width, height: pixelSize.height)
        }
        imageView.isHidden = false
        backgroundColor = .clear
        animatedRasterPlayback.start(data: data, imageView: imageView, maxPixelSize: 1_600)
        configureLoadedAccessibility()
        publishPreparedGeometry()
    }

    /// Commit web-rendered image geometry and retain prepared data. Runway
    /// probes stop here: WKWebView is created and loaded only after a real
    /// display cell activates this view.
    private func showSVGLoadedState(
        data: Data,
        mimeType: String,
        aspectRatio: CGFloat?
    ) {
        showSVGLoadingWebState()

        if let aspectRatio,
           let heightToWidthRatio = ImageViewportSizing.validatedHeightToWidthRatio(
               1.0 / aspectRatio
           ) {
            applyFittedDisplayHeight(width: 1, height: heightToWidthRatio)
        } else {
            setDisplayHeight(Self.loadingPlaceholderHeight)
        }

        svgPreviewData = data
        svgPreviewMimeType = mimeType
        publishPreparedGeometry()
        if preparesForDisplay {
            activatePreparedDisplay()
        }
    }

    /// Called when a prepared runway view moves into a real collection cell.
    func activatePreparedDisplay() {
        preparesForDisplay = true
        guard let data = svgPreviewData,
              let mimeType = svgPreviewMimeType else { return }
        let webView = ensureSVGWebView()
        queueSVGHTML(makeSVGHTML(data: data, mimeType: mimeType), in: webView)
        flushSVGIfReady()
    }

    /// Create an HTML document that embeds image data for WKWebView rendering.
    /// Uses a data URI via `<img>` for simplicity and consistency with
    /// `AnimatedImageWebContainerView`.
    private func makeSVGHTML(data: Data, mimeType: String) -> String {
        let base64 = data.base64EncodedString()
        return """
        <!doctype html>
        <html>
        <head>
          <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
          <meta http-equiv="Content-Security-Policy" content="\(ImagePreviewWebSecurity.contentSecurityPolicy)">
          <style>
            html, body {
              margin: 0; padding: 0;
              background: transparent;
              overflow: hidden;
              width: 100%; height: 100%;
            }
            body {
              display: flex;
              align-items: center;
              justify-content: center;
            }
            img {
              display: block;
              max-width: 100%;
              max-height: 100%;
              width: 100%;
              height: auto;
            }
          </style>
        </head>
        <body>
          <img src="data:\(mimeType);base64,\(base64)" />
        </body>
        </html>
        """
    }

    private func flushSVGIfReady() {
        guard let webView = svgWebView else { return }
        guard canLoadSVGHTML(in: webView) else {
            svgHTMLTracker.markNotReady()
            return
        }
        if let html = svgHTMLTracker.markReady() {
            beginSVGHTMLLoad(html, in: webView)
        }
    }

    private func queueSVGHTML(_ html: String, in webView: ReviewCommentWKWebView) {
        let canLoad = canLoadSVGHTML(in: webView)
        if !canLoad {
            svgHTMLTracker.markNotReady()
        }
        if let html = svgHTMLTracker.setContent(html) {
            beginSVGHTMLLoad(html, in: webView)
            return
        }
        if canLoad, let html = svgHTMLTracker.markReady() {
            beginSVGHTMLLoad(html, in: webView)
        }
    }

    private func beginSVGHTMLLoad(_ html: String, in webView: ReviewCommentWKWebView) {
        // A reload of an already painted view must not cover it. Hiding here
        // used to stick when the tracker suppressed the reload, and a hidden
        // reload after window return can also fail to finish.
        if webView.isHidden {
            ensureSVGTapOverlay().isHidden = true
        }
        webView.loadHTMLString(html, baseURL: nil)
    }

    private func canLoadSVGHTML(in webView: ReviewCommentWKWebView) -> Bool {
        window != nil
            && bounds.width > 0
            && bounds.height > 0
            && webView.bounds.width > 0
            && webView.bounds.height > 0
    }

    private func ensureSVGTapOverlay() -> UIControl {
        if let existing = svgTapOverlay {
            return existing
        }

        let overlay = UIControl()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.backgroundColor = .clear
        overlay.isUserInteractionEnabled = true
        overlay.accessibilityIdentifier = "markdown-image.svg.tap-overlay"
        overlay.isAccessibilityElement = false
        overlay.addTarget(self, action: #selector(handleSVGTap), for: .touchUpInside)

        addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: mediaGuide.topAnchor),
            overlay.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor),
            overlay.bottomAnchor.constraint(equalTo: mediaGuide.bottomAnchor),
        ])
        svgTapOverlay = overlay
        return overlay
    }

    /// Lazily create and configure the WKWebView for SVG rendering.
    private func ensureSVGWebView() -> ReviewCommentWKWebView {
        if let existing = svgWebView {
            return existing
        }
        let webView = ReviewCommentWKWebView(frame: .zero, configuration: ImagePreviewWebSecurity.makeConfiguration())
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.backgroundColor = .clear
        webView.navigationDelegate = self
        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleSVGTap))
        tapGesture.cancelsTouchesInView = false
        webView.addGestureRecognizer(tapGesture)
        if #available(iOS 16.4, *) {
            webView.isInspectable = false
        }
        webView.isHidden = true

        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: mediaGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: mediaGuide.bottomAnchor),
        ])

        svgWebView = webView
        return webView
    }

    private func showSVGLoadingWebState() {
        clearLoadedAccessibility()
        let palette = ThemeRuntimeState.currentPalette()
        backgroundColor = palette.ui.bgHighlight
        spinner.color = palette.ui.comment
        spinner.startAnimating()
        altLabel.isHidden = true
        errorLabel.isHidden = true
        imageView.isHidden = true
        hideRemotePrompt()
        svgWebView?.isHidden = true
        svgTapOverlay?.isHidden = true
        isHidden = false
    }

    private func finishSVGWebLoad() {
        guard svgPreviewData != nil else { return }
        spinner.stopAnimating()
        altLabel.isHidden = true
        errorLabel.isHidden = true
        hideRemotePrompt()
        imageView.isHidden = true
        svgWebView?.isHidden = false
        svgTapOverlay?.isHidden = false
        backgroundColor = .clear
        configureLoadedAccessibility()
    }

    private func recoverSVGWebLoad() {
        guard svgPreviewData != nil else { return }
        showSVGLoadingWebState()
        svgHTMLTracker.markProcessTerminated()
        flushSVGIfReady()
    }

    /// The failed state: the alt text, or for a credential the server refused
    /// (`~/.ssh/id_ed25519`, a `.env`) the server's reason beside it.
    private func showErrorState(alt: String, error: Error) {
        guard let refusal = APIError.credentialFileRefusal(error) else {
            showMessageState(text: bracketedFallbackText(for: alt))
            return
        }
        showMessageState(text: normalizedAltText(alt).map { "[\($0) — \(refusal)]" } ?? "[\(refusal)]")
    }

    private func showBlockedRemoteState(alt: String) {
        let text: String
        if let alt = normalizedAltText(alt) {
            text = "[\(alt) — remote image blocked]"
        } else {
            text = "[remote image blocked]"
        }
        showMessageState(text: text)
    }

    private func showMessageState(text: String) {
        clearLoadedAccessibility()
        spinner.stopAnimating()
        altLabel.isHidden = true
        imageView.isHidden = true
        hideRemotePrompt()
        svgWebView?.isHidden = true
        svgTapOverlay?.isHidden = true

        let palette = ThemeRuntimeState.currentPalette()
        errorLabel.textColor = palette.ui.comment
        errorLabel.text = text
        errorLabel.isHidden = false
        setDisplayHeight(Self.loadingPlaceholderHeight)
        backgroundColor = palette.ui.bgHighlight
        isHidden = false
        publishPreparedGeometry()
    }

    private func publishPreparedGeometry() {
        onPreparedGeometry?(heightConstraint?.constant ?? Self.loadingPlaceholderHeight)
    }

    private func invalidateTimelineLayout() {
        // Image decode commonly completes while the user is scrolled up and
        // detached from bottom. Soft invalidation is skipped in that state and
        // can leave the assistant row cut off until another interaction.
        // Force-invalidate so self-sizing adopts the loaded image height now.
        // Defer off the current turn: Build 51 published height from the
        // diffable cell provider while `isPerformingLayout` was already false,
        // and a synchronous `invalidateLayout()` re-entered that provider.
        ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(
            startingAt: self,
            deferToNextRunLoop: true
        )
    }

    override func accessibilityActivate() -> Bool {
        guard isAccessibilityElement else { return false }
        if !imageView.isHidden {
            return openRasterPreview()
        }
        if svgTapOverlay.map({ !$0.isHidden }) == true {
            return openSVGPreview()
        }
        return false
    }

    @objc private func handleTap() {
        _ = openRasterPreview()
    }

    @discardableResult
    private func openRasterPreview() -> Bool {
        if let data = animatedRasterData, let mimeType = animatedRasterMimeType {
            if ChatReaderOpenLookup.open(.imageData(data, mimeType: mimeType), from: self) {
                return true
            }
            if let presenter = presenterPreferringReader() {
                FullScreenImageDataPreviewPresenter.present(
                    data: data,
                    mimeType: mimeType,
                    from: presenter
                )
            } else {
                FullScreenImageDataPreviewPresenter.present(data: data, mimeType: mimeType, near: self)
            }
            return true
        }
        guard let image = imageView.image, !imageView.isHidden else { return false }
        if ChatReaderOpenLookup.open(.image(image), from: self) {
            return true
        }
        if let presenter = presenterPreferringReader() {
            FullScreenImageViewController.present(image: image, from: presenter)
        } else {
            FullScreenImageViewController.present(image: image, near: self)
        }
        return true
    }

    @objc private func handleSVGTap() {
        _ = openSVGPreview()
    }

    @discardableResult
    private func openSVGPreview() -> Bool {
        guard let data = svgPreviewData,
              svgTapOverlay.map({ !$0.isHidden }) == true else { return false }
        if ChatReaderOpenLookup.open(
            .imageData(data, mimeType: svgPreviewMimeType),
            from: self
        ) {
            return true
        }
        guard let presenter = presenterPreferringReader() else { return false }

        FullScreenImageDataPreviewPresenter.present(
            data: data,
            mimeType: svgPreviewMimeType,
            from: presenter
        )
        return true
    }

    /// The presenter for an image's full-screen preview: a full-screen reader on
    /// top (or containing the image's controller) wins over the nearest controller.
    private func presenterPreferringReader() -> UIViewController? {
        if var active = window?.rootViewController {
            while let presented = active.presentedViewController {
                active = presented
            }
            if active is FullScreenCodeViewController {
                return active
            }
        }

        guard let viewController = nearestViewController else { return nil }
        var ancestor: UIViewController? = viewController
        while let node = ancestor {
            if node is FullScreenCodeViewController {
                return node
            }
            ancestor = node.parent
        }
        return viewController
    }
}

#if DEBUG
extension NativeMarkdownImageView {
    func debugSetDisplayHeightForTesting(_ height: CGFloat) {
        setDisplayHeight(height)
    }

    /// What a fit at `width` gives for the image that is on screen now.
    func debugFittedHeightForTesting(width: CGFloat, screenHeight: CGFloat?) -> CGFloat? {
        guard let size = imageView.image?.size, size.width > 0, size.height > 0 else { return nil }
        return ImageViewportSizing.fittedHeight(
            forWidth: width,
            heightToWidthRatio: ImageViewportSizing.validatedHeightToWidthRatio(
                width: size.width,
                height: size.height
            ) ?? 1,
            surface: .inlineProse,
            screenHeight: screenHeight
        )
    }

    /// Which of this view's states is showing, for a layout test's failure message.
    var debugStateForTesting: String {
        let alt = altLabel.isHidden ? "-" : (altLabel.text ?? "")
        let error = errorLabel.isHidden ? "-" : (errorLabel.text ?? "")
        let prompt = remotePromptStack.isHidden ? "-" : "shown"
        return "spinner=\(!spinner.isHidden) alt=\(alt) error=\(error)"
            + " prompt=\(prompt) url=\(currentURL?.lastPathComponent ?? "nil")"
    }

    var debugHasRasterPreviewForTesting: Bool {
        imageView.image != nil && !imageView.isHidden
    }

    var debugDataPreviewMimeTypeForTesting: String? {
        animatedRasterMimeType ?? svgPreviewMimeType
    }

    var debugWebRendererSettledForTesting: Bool {
        guard svgPreviewData != nil,
              let svgWebView else { return false }
        return !svgWebView.isLoading && !svgWebView.isHidden
    }

    var debugWebRendererForTesting: WKWebView? {
        svgWebView
    }

    var debugDataPreviewTapTargetForTesting: UIControl? {
        svgTapOverlay
    }

    func debugOpenRasterPreviewForTesting() {
        handleTap()
    }

    var debugPreparedDisplayWidthForTesting: CGFloat? { preferredDisplayWidth }
    var debugHasPreparedArtifactForTesting: Bool {
        imageView.image != nil || svgPreviewData != nil
    }
    var debugHasSVGWebViewForTesting: Bool { svgWebView != nil }
    var debugIsSVGArtifactForTesting: Bool {
        svgPreviewData != nil && svgPreviewMimeType == "image/svg+xml"
    }

    static var debugPreparedOperationCountForTesting: Int {
        debugPreparedOperationCount
    }

    static func debugResetPreparedArtifactsForTesting() {
        _ = MarkdownMediaCaches.trim()
        inFlightLoads.values.forEach { $0.task.cancel() }
        inFlightLoads.removeAll()
        debugPreparedOperationCount = 0
        debugRasterDecodeGateForTesting = nil
    }
}
#endif

extension NativeMarkdownImageView: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if HTMLContentSecurity.isCurrentFileReadURL(navigationAction.request.url) {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(navigationAction.navigationType == .other ? .allow : .cancel)
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishSVGWebLoad()
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        recoverSVGWebLoad()
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        recoverSVGWebLoad()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        recoverSVGWebLoad()
    }
}

enum RemoteMarkdownImagePolicy {
    enum Decision: Equatable {
        case internalImageURL
        case loadableRemote
        case blockedRemote
        case unsupported
    }

    typealias ResolveHost = @Sendable (_ host: String) async throws -> [String]

    static func decision(for url: URL) -> Decision {
        if SessionFileURL.parse(url) != nil
            || WorkspaceFileURL.parse(url) != nil
            || HostFileURL.parse(url) != nil {
            return .internalImageURL
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .unsupported
        }

        guard scheme == "https" else {
            return .blockedRemote
        }

        guard let host = normalizedHost(for: url), isPublicNetworkHost(host) else {
            return .blockedRemote
        }

        return .loadableRemote
    }

    static func resolvedDecision(
        for url: URL,
        resolveHost: ResolveHost = RemoteMarkdownImageHostResolver.resolve
    ) async -> Decision {
        let initialDecision = decision(for: url)
        guard initialDecision == .loadableRemote,
              let host = normalizedHost(for: url) else {
            return initialDecision
        }

        do {
            let addresses = try await resolveHost(host)
            guard !addresses.isEmpty else { return .blockedRemote }
            return addresses.allSatisfy(isResolvedPublicAddress) ? .loadableRemote : .blockedRemote
        } catch {
            return .blockedRemote
        }
    }

    private static func normalizedHost(for url: URL) -> String? {
        guard var host = url.host(percentEncoded: false)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return nil
        }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        host = host.lowercased()
        if host.hasSuffix(".") {
            host.removeLast()
        }
        return host.isEmpty ? nil : host
    }

    private static func isResolvedPublicAddress(_ address: String) -> Bool {
        if let ipv4 = IPv4Address(address) {
            return !isBlockedIPv4(Array(ipv4.rawValue))
        }

        if let ipv6 = IPv6Address(address) {
            return !isBlockedIPv6(Array(ipv6.rawValue))
        }

        return false
    }

    private static func isPublicNetworkHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return false
        }

        if let ipv4 = IPv4Address(host) {
            return !isBlockedIPv4(Array(ipv4.rawValue))
        }

        if let ipv6 = IPv6Address(host) {
            return !isBlockedIPv6(Array(ipv6.rawValue))
        }

        // Unqualified names are commonly local-network hosts. Requiring a dot
        // keeps direct remote markdown images on public DNS names unless the
        // URL is one of Oppi's workspace/session file API URLs handled above.
        return host.contains(".")
    }

    private static func isBlockedIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return true }
        switch bytes[0] {
        case 0, 10, 127:
            return true
        case 100:
            return (bytes[1] & 0b1100_0000) == 0b0100_0000 // 100.64.0.0/10
        case 169:
            return bytes[1] == 254 // link-local
        case 172:
            return (16 ... 31).contains(bytes[1])
        case 192:
            return bytes[1] == 168
        case 198:
            return bytes[1] == 18 || bytes[1] == 19 // benchmarking
        case 224 ... 255:
            return true // multicast and reserved ranges
        default:
            return false
        }
    }

    private static func isBlockedIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return true }
        if bytes.allSatisfy({ $0 == 0 }) { return true } // unspecified
        if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true } // loopback
        if bytes[0] == 0xfe && (bytes[1] & 0b1100_0000) == 0b1000_0000 { return true } // fe80::/10
        if (bytes[0] & 0b1111_1110) == 0b1111_1100 { return true } // fc00::/7
        if bytes[0] == 0xff { return true } // multicast
        if bytes[0] == 0x20, bytes[1] == 0x01, bytes[2] == 0x0d, bytes[3] == 0xb8 { return true } // docs

        let isIPv4Mapped = bytes.prefix(10).allSatisfy { $0 == 0 }
            && bytes[10] == 0xff
            && bytes[11] == 0xff
        if isIPv4Mapped {
            return isBlockedIPv4(Array(bytes[12 ... 15]))
        }

        return false
    }
}

private enum RemoteMarkdownImageLoadError: LocalizedError {
    case invalidResponse
    case httpStatus(Int)
    case invalidContentType(String?)
    case contentTooLarge(Int64)
    case blockedResolvedHost(String?)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Remote image response was invalid."
        case .httpStatus(let status):
            return "Remote image request failed with HTTP \(status)."
        case .invalidContentType(let contentType):
            return "Remote image content type is not allowed: \(contentType ?? "unknown")."
        case .contentTooLarge(let size):
            return "Remote image is too large: \(size) bytes."
        case .blockedResolvedHost(let host):
            return "Remote image resolved to a blocked address: \(host ?? "unknown")."
        }
    }
}

private enum RemoteMarkdownImageHostResolutionError: Error {
    case getaddrinfoFailed(Int32)
}

private enum RemoteMarkdownImageHostResolver {
    static func resolve(_ host: String) async throws -> [String] {
        try await Task.detached(priority: .userInitiated) {
            var hints = addrinfo(
                ai_flags: AI_ADDRCONFIG,
                ai_family: AF_UNSPEC,
                ai_socktype: SOCK_STREAM,
                ai_protocol: IPPROTO_TCP,
                ai_addrlen: 0,
                ai_canonname: nil,
                ai_addr: nil,
                ai_next: nil
            )
            var infoPointer: UnsafeMutablePointer<addrinfo>?
            let result = getaddrinfo(host, nil, &hints, &infoPointer)
            guard result == 0, let first = infoPointer else {
                throw RemoteMarkdownImageHostResolutionError.getaddrinfoFailed(result)
            }
            defer { freeaddrinfo(first) }

            var addresses: Set<String> = []
            var cursor: UnsafeMutablePointer<addrinfo>? = first
            while let current = cursor {
                var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let err = getnameinfo(
                    current.pointee.ai_addr,
                    current.pointee.ai_addrlen,
                    &hostBuffer,
                    socklen_t(hostBuffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if err == 0 {
                    let hostBytes = hostBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                    if let host = String(bytes: hostBytes, encoding: .utf8) {
                        addresses.insert(host)
                    }
                }
                cursor = current.pointee.ai_next
            }
            return Array(addresses)
        }.value
    }
}

private final class RemoteMarkdownImageRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let resolveHost: RemoteMarkdownImagePolicy.ResolveHost

    init(resolveHost: @escaping RemoteMarkdownImagePolicy.ResolveHost) {
        self.resolveHost = resolveHost
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url else {
            completionHandler(nil)
            return
        }

        Task {
            let decision = await RemoteMarkdownImagePolicy.resolvedDecision(for: url, resolveHost: resolveHost)
            completionHandler(decision == .loadableRemote ? request : nil)
        }
    }
}

private enum RemoteMarkdownImageFetcher {
    private static let maxBytes = 8 * 1_024 * 1_024

    /// The picture's bytes and the version its server named (`ETag`); holding
    /// that version asks with `If-None-Match`, and a `304` returns it.
    static func fetch(
        _ url: URL,
        holding held: FileVersion?,
        resolveHost: @escaping RemoteMarkdownImagePolicy.ResolveHost = RemoteMarkdownImageHostResolver.resolve
    ) async throws -> FileRead {
        guard await RemoteMarkdownImagePolicy.resolvedDecision(for: url, resolveHost: resolveHost) == .loadableRemote else {
            throw RemoteMarkdownImageLoadError.blockedResolvedHost(url.host(percentEncoded: false))
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(
            "image/avif,image/heic,image/heif,image/webp,image/png,image/jpeg,image/gif,image/svg+xml;q=0.9,*/*;q=0.1",
            forHTTPHeaderField: "Accept"
        )
        let ifNoneMatch = held?.ifNoneMatch(for: url)
        request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false

        let delegate = RemoteMarkdownImageRedirectDelegate(resolveHost: resolveHost)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(for: request)
        if let held, ifNoneMatch != nil, (response as? HTTPURLResponse)?.statusCode == 304 { return .notModified(held) }
        try validate(response: response)

        var data = Data()
        let expectedLength = response.expectedContentLength
        if expectedLength > 0 {
            data.reserveCapacity(min(Int(expectedLength), maxBytes))
        }
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxBytes {
                throw RemoteMarkdownImageLoadError.contentTooLarge(Int64(data.count))
            }
        }
        return .modified(data, version: FileVersion(location: url, response: response))
    }

    private static func validate(response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw RemoteMarkdownImageLoadError.invalidResponse
        }
        guard (200 ..< 300).contains(httpResponse.statusCode) else {
            throw RemoteMarkdownImageLoadError.httpStatus(httpResponse.statusCode)
        }
        let expectedLength = response.expectedContentLength
        if expectedLength > Int64(maxBytes) {
            throw RemoteMarkdownImageLoadError.contentTooLarge(expectedLength)
        }
        guard isAllowedContentType(response.mimeType) else {
            throw RemoteMarkdownImageLoadError.invalidContentType(response.mimeType)
        }
    }

    private static func isAllowedContentType(_ mimeType: String?) -> Bool {
        guard let mimeType = mimeType?.lowercased(), !mimeType.isEmpty else {
            return false
        }
        return mimeType == "image/png"
            || mimeType == "image/jpeg"
            || mimeType == "image/jpg"
            || mimeType == "image/gif"
            || mimeType == "image/webp"
            || mimeType == "image/svg+xml"
            || mimeType == "image/avif"
            || mimeType == "image/heic"
            || mimeType == "image/heif"
    }
}
