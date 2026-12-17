import UIKit

/// The user row's strip of inline images: thumbnails of attached images and of
/// image paths the message names. It owns their fetch, decode, cache lookups and
/// the cancellation of that work when the row is configured again.
final class UserTimelineImageStripView: UIScrollView {
    private final class PathPillTapHandler: NSObject {
        weak var owner: UserTimelineImageStripView?
        let pill: UserMessagePathPill

        init(owner: UserTimelineImageStripView, pill: UserMessagePathPill) {
            self.owner = owner
            self.pill = pill
        }

        @MainActor
        @objc func handleTap() {
            owner?.onOpenPathPill?(pill)
        }
    }

    /// Opens the file behind an inline image path's thumbnail.
    var onOpenPathPill: ((UserMessagePathPill) -> Void)?
    /// Conversation rows open on their newest image: the row scrolls the strip to
    /// its trailing edge at its next layout (`scrollToTrailingEdgeIfNeeded`).
    private(set) var needsScrollToTrailingEdge = false

    private static let standardThumbnailSize: CGFloat = 80
    private static let conversationSingleThumbnailSize: CGFloat = 200
    private static let conversationMultiThumbnailSize: CGFloat = 120
    private static let thumbnailCornerRadius: CGFloat = TimelineBubbleStyle.thumbnailCornerRadius
    private static let conversationThumbnailCornerRadius: CGFloat = 14
    private static let standardLeadingInset: CGFloat = 24

    private let imageStack = UIStackView()
    private lazy var imageStackLeadingConstraint = imageStack.leadingAnchor.constraint(
        equalTo: contentLayoutGuide.leadingAnchor,
        constant: Self.standardLeadingInset
    )
    private lazy var heightConstraint = heightAnchor.constraint(equalToConstant: Self.standardThumbnailSize)
    /// Conversation chrome only: hugs the thumbnails up to the width the row allows,
    /// so a trailing-aligned strip stays flush with the bubble.
    private lazy var hugWidthConstraint: NSLayoutConstraint = {
        let constraint = frameLayoutGuide.widthAnchor.constraint(equalTo: contentLayoutGuide.widthAnchor)
        constraint.priority = .defaultHigh
        return constraint
    }()
    private var isConversationUser = false
    private var decodeTasks: [Task<Void, Never>] = []
    private var thumbnailViews: [UIView] = []
    private var pathPillTapHandlers: [PathPillTapHandler] = []

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        showsHorizontalScrollIndicator = false
        clipsToBounds = false

        imageStack.translatesAutoresizingMaskIntoConstraints = false
        imageStack.axis = .horizontal
        imageStack.spacing = 8
        addSubview(imageStack)

        NSLayoutConstraint.activate([
            imageStack.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor),
            imageStackLeadingConstraint,
            imageStack.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor),
            imageStack.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor),
            imageStack.heightAnchor.constraint(equalTo: frameLayoutGuide.heightAnchor),
            heightConstraint,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Standard rows inset the strip under the prompt glyph and let thumbnails
    /// overhang; conversation rows hug, clip, and sit flush with the bubble.
    func applyChrome(isConversation: Bool, isConversationUser: Bool) {
        self.isConversationUser = isConversationUser
        hugWidthConstraint.isActive = isConversation
        imageStackLeadingConstraint.constant = isConversationUser ? 0 : Self.standardLeadingInset
        clipsToBounds = isConversationUser
    }

    /// Called from the row's layout once the row has a width.
    func scrollToTrailingEdgeIfNeeded() {
        guard needsScrollToTrailingEdge, !isHidden else { return }
        layoutIfNeeded()
        guard bounds.width > 0 else { return }
        needsScrollToTrailingEdge = false
        let targetX: CGFloat = effectiveUserInterfaceLayoutDirection == .rightToLeft
            ? 0
            : max(0, contentSize.width - bounds.width)
        if abs(contentOffset.x - targetX) > 0.5 {
            contentOffset = CGPoint(x: targetX, y: 0)
        }
    }

    private static func thumbnailSize(isConversationUser: Bool, count: Int) -> CGFloat {
        guard isConversationUser else { return standardThumbnailSize }
        return count <= 1 ? conversationSingleThumbnailSize : conversationMultiThumbnailSize
    }

    /// Rebuilds the thumbnails, cancelling every fetch and decode the last build started.
    func update(
        images: [ImageAttachment],
        inlineImagePathPills: [UserMessagePathPill],
        palette: ThemePalette,
        fetchWorkspaceFileData: ((_ path: String) async throws -> Data)?,
        fetchSessionAttachment: ((_ attachmentId: String, _ sessionId: String?) async throws -> Data)?
    ) {
        // Cancel outstanding decodes.
        for task in decodeTasks { task.cancel() }
        decodeTasks.removeAll()

        // Clear previous thumbnails.
        for view in thumbnailViews {
            imageStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        thumbnailViews.removeAll()
        pathPillTapHandlers.removeAll()

        let isConversationUser = self.isConversationUser
        let totalMediaCount = images.count + inlineImagePathPills.count
        let hasAnyInlineMedia = totalMediaCount > 0
        isHidden = !hasAnyInlineMedia
        let thumbnailSize = Self.thumbnailSize(isConversationUser: isConversationUser, count: totalMediaCount)
        if heightConstraint.constant != thumbnailSize {
            heightConstraint.constant = thumbnailSize
        }
        needsScrollToTrailingEdge = isConversationUser && hasAnyInlineMedia
        if !needsScrollToTrailingEdge { contentOffset = .zero }
        guard hasAnyInlineMedia else { return }

        let borderColor = palette.ui.comment.withAlphaComponent(TimelineBubbleStyle.thumbnailBorderAlpha).cgColor

        for (index, attachment) in images.enumerated() {
            let container = makeThumbnailContainer(
                size: thumbnailSize,
                borderColor: borderColor,
                accessibilityIdentifier: "chat.user.thumbnail.\(index)",
                accessibilityLabel: "Attached image \(index + 1)",
                // A stored reference names the image's size, so the placeholder already has
                // its shape while the bytes are fetched.
                aspectRatio: attachment.storedAttachmentID == nil ? nil : attachment.aspectRatio
            )

            container.isUserInteractionEnabled = true

            imageStack.addArrangedSubview(container)
            thumbnailViews.append(container)

            // A committed message names a stored attachment; the slot above is already
            // reserved at thumbnail size, so the strip never jumps when the bytes land.
            if let attachmentID = attachment.storedAttachmentID {
                let ownerSession = attachment.attachmentSessionId
                // Ids are content-addressed and immutable, so a decoded thumbnail is reused
                // instead of downloading the image again when this cell is configured.
                if let cached = ImageDecodeCache.storedAttachmentThumbnail(
                    for: attachmentID,
                    sessionId: ownerSession
                ) {
                    installStoredThumbnail(
                        content: .image(cached),
                        in: container,
                        attachment: attachment,
                        fetch: fetchSessionAttachment
                    )
                    continue
                }
                guard let fetch = fetchSessionAttachment else {
                    // No API client yet: the row keeps its slot and says the image is
                    // unavailable rather than spinning forever.
                    installUnavailableThumbnail(in: container, palette: palette, symbolName: "photo.badge.exclamationmark")
                    continue
                }
                let mimeType = attachment.mimeType
                let task = Task { [weak self, weak container] in
                    do {
                        let data = try await fetch(attachmentID, ownerSession)
                        guard !Task.isCancelled else { return }
                        let content = await Task.detached(priority: .userInitiated) {
                            UserTimelineImageThumbnailView.decode(data: data, mimeType: mimeType)
                        }.value
                        guard !Task.isCancelled, let self, let container else { return }
                        // Keep the small decoded image, never the downloaded bytes.
                        if case .image(let image) = content {
                            ImageDecodeCache.storeStoredAttachmentThumbnail(image, for: attachmentID, sessionId: ownerSession)
                        }
                        self.installStoredThumbnail(content: content, in: container, attachment: attachment, fetch: fetch)
                    } catch {
                        guard !Task.isCancelled, let self, let container else { return }
                        self.installUnavailableThumbnail(in: container, palette: palette)
                    }
                }
                decodeTasks.append(task)
                continue
            }

            if let data = Data(base64Encoded: attachment.data, options: .ignoreUnknownCharacters) {
                installThumbnail(data: data, mimeType: attachment.mimeType, in: container, allowsFullscreen: true)
            } else {
                installUnavailableThumbnail(in: container, palette: palette, symbolName: "photo.badge.exclamationmark")
            }
        }

        for (offset, pill) in inlineImagePathPills.enumerated() {
            let container = makeThumbnailContainer(
                size: thumbnailSize,
                borderColor: borderColor,
                accessibilityIdentifier: "chat.user.inline-path-thumbnail.\(offset)",
                accessibilityLabel: pill.label
            )
            let tapHandler = PathPillTapHandler(owner: self, pill: pill)
            let tap = UITapGestureRecognizer(target: tapHandler, action: #selector(PathPillTapHandler.handleTap))
            container.addGestureRecognizer(tap)
            container.isUserInteractionEnabled = true
            pathPillTapHandlers.append(tapHandler)

            imageStack.addArrangedSubview(container)
            thumbnailViews.append(container)

            guard let fetch = fetchWorkspaceFileData else { continue }
            let ext = (pill.path as NSString).pathExtension.lowercased()
            let mimeType = MediaMimeType.imageMimeType(forPathExtension: ext) ?? "application/octet-stream"
            let task = Task { [weak self, weak container] in
                do {
                    let data = try await fetch(pill.path)
                    guard !Task.isCancelled, let self, let container else { return }
                    self.installThumbnail(data: data, mimeType: mimeType, in: container, allowsFullscreen: false)
                } catch {
                    guard !Task.isCancelled, let self, let container else { return }
                    self.installUnavailableThumbnail(in: container, palette: palette)
                }
            }
            decodeTasks.append(task)
        }
    }

    private func installThumbnail(data: Data, mimeType: String, in container: UIView, allowsFullscreen: Bool) {
        container.subviews.forEach { $0.removeFromSuperview() }
        let thumbnail = UserTimelineImageThumbnailView(fillsBounds: isConversationUser)
        thumbnail.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(thumbnail)
        pinThumbnailContent(thumbnail, in: container)
        let task = Task { [weak thumbnail] in
            let content = await Task.detached(priority: .userInitiated) {
                UserTimelineImageThumbnailView.decode(data: data, mimeType: mimeType)
            }.value
            guard !Task.isCancelled, let thumbnail else { return }
            thumbnail.apply(content, data: data, mimeType: mimeType, allowsFullscreen: allowsFullscreen)
        }
        decodeTasks.append(task)
    }

    /// A stored attachment's thumbnail. The view draws what was decoded; opening it fetches
    /// the full bytes then, so scrolling past a photo never keeps its downloads in memory.
    private func installStoredThumbnail(
        content: UserTimelineImageThumbnailView.Content,
        in container: UIView,
        attachment: ImageAttachment,
        fetch: ((_ attachmentId: String, _ sessionId: String?) async throws -> Data)?
    ) {
        container.subviews.forEach { $0.removeFromSuperview() }
        let thumbnail = UserTimelineImageThumbnailView(fillsBounds: isConversationUser)
        thumbnail.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(thumbnail)
        pinThumbnailContent(thumbnail, in: container)
        let attachmentID = attachment.storedAttachmentID
        let ownerSession = attachment.attachmentSessionId
        let mimeType = attachment.mimeType
        var onTap: (() -> Void)?
        if let fetch, let attachmentID, !content.isFailure {
            onTap = { [weak thumbnail] in
                guard let thumbnail else { return }
                Task { [weak thumbnail] in
                    guard let data = try? await fetch(attachmentID, ownerSession),
                          let thumbnail else { return }
                    if ChatReaderOpenLookup.open(.imageData(data, mimeType: mimeType), from: thumbnail) {
                        return
                    }
                    FullScreenImageDataPreviewPresenter.present(data: data, mimeType: mimeType, near: thumbnail)
                }
            }
        }
        thumbnail.apply(content, onTap: onTap)
    }

    private func installUnavailableThumbnail(in container: UIView, palette: ThemePalette, symbolName: String = "photo") {
        container.subviews.forEach { $0.removeFromSuperview() }
        let fallback = UIImageView(image: UIImage(systemName: symbolName))
        fallback.translatesAutoresizingMaskIntoConstraints = false
        fallback.tintColor = palette.ui.comment
        fallback.contentMode = .scaleAspectFit
        container.addSubview(fallback)
        pinThumbnailContent(fallback, in: container, inset: 18)
    }

    private func makeThumbnailContainer(
        size: CGFloat,
        borderColor: CGColor,
        accessibilityIdentifier: String,
        accessibilityLabel: String,
        aspectRatio: CGFloat? = nil
    ) -> UIView {
        let cornerRadius = isConversationUser ? Self.conversationThumbnailCornerRadius : Self.thumbnailCornerRadius
        let cornerCurve: CALayerCornerCurve = isConversationUser ? .continuous : .circular
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.layer.cornerRadius = cornerRadius
        container.layer.cornerCurve = cornerCurve
        container.layer.borderWidth = 1
        container.layer.borderColor = borderColor
        container.clipsToBounds = true
        container.backgroundColor = ThemeRuntimeState.currentPalette().bgHighlight
        container.isAccessibilityElement = true
        container.accessibilityIdentifier = accessibilityIdentifier
        container.accessibilityLabel = accessibilityLabel
        if let aspectRatio {
            // Image aspect inside the fixed thumbnail slot: width `size`, height `size/ratio` (clamped).
            let placeholder = UIView()
            placeholder.translatesAutoresizingMaskIntoConstraints = false
            placeholder.backgroundColor = ThemeRuntimeState.currentPalette().bg.withAlphaComponent(0.35)
            placeholder.layer.cornerRadius = cornerRadius
            placeholder.layer.cornerCurve = cornerCurve
            placeholder.isUserInteractionEnabled = false
            container.addSubview(placeholder)
            let height = size / max(aspectRatio, 0.01)
            NSLayoutConstraint.activate([
                placeholder.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                placeholder.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                placeholder.widthAnchor.constraint(equalToConstant: size),
                placeholder.heightAnchor.constraint(equalToConstant: min(size, height)),
            ])
        }
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        container.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            container.widthAnchor.constraint(equalToConstant: size),
            container.heightAnchor.constraint(equalToConstant: size),
        ])
        return container
    }

    private func pinThumbnailContent(_ view: UIView, in container: UIView, inset: CGFloat = 0) {
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor, constant: inset),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -inset),
        ])
    }
}

/// UIKit-only thumbnail; the strip owns decode cancellation and path-pill taps.
@MainActor
private final class UserTimelineImageThumbnailView: UIView {
    enum Content: Sendable {
        case image(UIImage)
        case animatedRaster(Data)
        case web(String)
        case failure

        var isFailure: Bool {
            if case .failure = self { return true }
            return false
        }
    }

    private let fillsBounds: Bool
    private var onTap: (() -> Void)?

    init(fillsBounds: Bool = false) {
        self.fillsBounds = fillsBounds
        super.init(frame: .zero)
        let spinner = UIActivityIndicatorView(style: .medium)
        install(spinner)
        spinner.startAnimating()
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    nonisolated static func decode(data: Data, mimeType: String) -> Content {
        let info = ImageMediaInspector.inspect(data: data, mimeType: mimeType)
        if info.prefersWebRenderer {
            let mime = MediaMimeType.safeImageMimeType(info.normalizedMimeType, fallback: "image/svg+xml")
            return .web("data:\(mime);base64,\(data.base64EncodedString())")
        }
        if info.isAnimated {
            return .animatedRaster(data)
        }
        if let image = ImageMediaInspector.downsampledImage(data: data, maxPixelSize: 512) {
            return .image(image)
        }
        if MediaMimeType.isSupportedImageMimeType(info.normalizedMimeType) {
            let mime = MediaMimeType.safeImageMimeType(info.normalizedMimeType)
            return .web("data:\(mime);base64,\(data.base64EncodedString())")
        }
        return .failure
    }

    /// Renders `content` with the bytes it was decoded from: the caller keeps that data only
    /// where it already needed it (an inline base64 image or a session file).
    func apply(_ content: Content, data: Data, mimeType: String, allowsFullscreen: Bool) {
        switch content {
        case .image(let image):
            onTap = { [weak self] in
                guard let self else { return }
                let resolved = UIImage(data: data) ?? image
                if ChatReaderOpenLookup.open(.image(resolved), from: self) {
                    return
                }
                ToolTimelineRowPresentationHelpers.presentFullScreenImage(resolved, from: self)
            }
        case .animatedRaster, .web:
            onTap = { [weak self] in
                guard let self else { return }
                if ChatReaderOpenLookup.open(
                    .imageData(data, mimeType: mimeType),
                    from: self
                ) {
                    return
                }
                FullScreenImageDataPreviewPresenter.present(data: data, mimeType: mimeType, near: self)
            }
        case .failure:
            onTap = nil
        }
        render(content)
        if allowsFullscreen, onTap != nil {
            setTap(enabled: true)
        } else {
            setTap(enabled: false)
        }
    }

    /// Renders `content` without keeping the bytes it was decoded from; a tap runs `onTap`,
    /// which fetches the full image then.
    func apply(_ content: Content, onTap: (() -> Void)?) {
        self.onTap = onTap
        render(content)
        setTap(enabled: onTap != nil)
    }

    private func render(_ content: Content) {
        subviews.forEach { $0.removeFromSuperview() }
        switch content {
        case .image(let image):
            let imageView = UIImageView(image: image)
            imageView.contentMode = fillsBounds ? .scaleAspectFill : .scaleAspectFit
            imageView.clipsToBounds = fillsBounds
            install(imageView)
        case .animatedRaster(let bytes):
            let player = InlineAnimatedRasterView(frame: .zero)
            player.contentMode = fillsBounds ? .scaleAspectFill : .scaleAspectFit
            player.clipsToBounds = fillsBounds
            player.display(data: bytes, maxPixelSize: 512)
            install(player)
        case .web(let dataURL):
            let web = AnimatedImageWebContainerView()
            web.isUserInteractionEnabled = false
            install(web)
            web.apply(dataURLString: dataURL)
        case .failure:
            let label = UILabel()
            label.text = String(localized: "Image preview unavailable")
            label.font = .preferredFont(forTextStyle: .caption2)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = ThemeRuntimeState.currentPalette().comment
            label.textAlignment = .center
            label.numberOfLines = 3
            let icon = UIImageView(image: UIImage(systemName: "photo.badge.exclamationmark"))
            icon.tintColor = label.textColor
            icon.contentMode = .scaleAspectFit
            let stack = UIStackView(arrangedSubviews: [icon, label])
            stack.axis = .vertical
            stack.alignment = .center
            stack.spacing = 4
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                icon.heightAnchor.constraint(equalToConstant: 16),
                stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            ])
        }
    }

    /// Path-pill containers alone own their tap, for static AND animated data.
    private func setTap(enabled: Bool) {
        isUserInteractionEnabled = enabled
        guard enabled else { return }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    @objc private func tapped() { onTap?() }

    private func install(_ view: UIView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}
