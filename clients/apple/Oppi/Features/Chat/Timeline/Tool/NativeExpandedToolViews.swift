import AVKit
import CryptoKit
import UIKit

final class NativeExpandedReadMediaView: UIView {
    private let rootStack = UIStackView()
    private var renderSignature: Int?
    private let maxInlineImagePixelSize: CGFloat = 1_600
    private let svgModeControl = UISegmentedControl(items: ["Preview", "Source"])
    private weak var svgPreviewToggleView: UIView?
    private weak var svgSourceToggleView: UIView?
    private var svgDisplayMode: SVGDisplayMode = .preview

    private enum SVGDisplayMode {
        case preview
        case source
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let targetWidth = max(1, targetSize.width > 0 ? targetSize.width : bounds.width)
        let stackSize = rootStack.systemLayoutSizeFitting(
            CGSize(width: targetWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        return CGSize(width: targetWidth, height: max(1, ceil(stackSize.height)))
    }

    func apply(
        output: String,
        isError: Bool,
        filePath: String?,
        startLine: Int,
        attachments: [ToolPresentationBuilder.ToolMediaAttachment],
        themeID: ThemeID,
        audioPlayer: AudioPlayerService?,
        sessionId: String? = nil,
        media: SessionMediaAccess,
        attachmentReconnect: ContentReconnectSignal? = nil
    ) {
        var hasher = Hasher()
        hasher.combine(output)
        hasher.combine(isError)
        hasher.combine(filePath ?? "")
        hasher.combine(startLine)
        hasher.combine(sessionId ?? "")
        for attachment in attachments {
            hasher.combine(attachment.id)
            hasher.combine(attachment.mimeType)
            hasher.combine(attachment.sizeBytes)
            hasher.combine(attachment.sha256)
            hasher.combine(attachment.width)
            hasher.combine(attachment.height)
        }
        hasher.combine(media.fetchAttachment != nil)
        hasher.combine(attachmentReconnect != nil)
        hasher.combine(media.makeAttachmentMediaSource != nil)
        hasher.combine(media.fetchSessionFile != nil)
        hasher.combine(media.makeSessionFileMediaSource != nil)
        hasher.combine(themeID.rawValue)
        if let audioPlayer {
            hasher.combine(ObjectIdentifier(audioPlayer).hashValue)
        }
        let signature = hasher.finalize()

        guard signature != renderSignature else { return }
        renderSignature = signature
        svgDisplayMode = .preview

        clearRows()

        let palette = themeID.palette
        let parsed = NativeExpandedReadMediaParser.parse(output)

        var displayText = parsed.strippedText
        var displayImages = parsed.images
        let isSVGFile = filePath?.lowercased().hasSuffix(".svg") == true
        var svgSourceText: String?
        var shouldRenderFetchedSVG = false
        if displayImages.isEmpty,
           let rawSVG = displayText.data(using: .utf8),
           MediaMimeType.isSVGData(rawSVG) {
            svgSourceText = displayText
            if MediaMimeType.isCompleteSVGData(rawSVG) {
                displayImages = [ImageExtractor.ExtractedImage(
                    base64: rawSVG.base64EncodedString(),
                    mimeType: "image/svg+xml",
                    range: displayText.startIndex..<displayText.endIndex
                )]
                displayText = ""
            } else if isSVGFile, media.fetchSessionFile != nil {
                shouldRenderFetchedSVG = true
                displayText = ""
            }
        } else if displayImages.isEmpty,
                  isSVGFile,
                  media.fetchSessionFile != nil,
                  parsed.audio.isEmpty {
            shouldRenderFetchedSVG = true
            svgSourceText = displayText.isEmpty ? nil : displayText
            displayText = ""
        }

        let imageAttachments = attachments.filter { $0.kind == "image" }
        let videoAttachments = attachments.filter { attachment in
            attachment.kind == "video" || attachment.mimeType.lowercased().hasPrefix("video/")
        }
        let isVideoFile = filePath.map { path in
            if case .video = FileKind.detect(from: path) { return true }
            return false
        } ?? false
        let hasVideoFileMediaSourceProvider = filePath != nil && media.makeSessionFileMediaSource != nil
        let shouldRenderFetchedVideo = isVideoFile && hasVideoFileMediaSourceProvider
        let hasRenderableImageAttachment = media.fetchAttachment != nil && !imageAttachments.isEmpty
        let hasRenderableVideoAttachment = media.makeAttachmentMediaSource != nil && !videoAttachments.isEmpty
        let hasRenderedImage = !displayImages.isEmpty || hasRenderableImageAttachment || shouldRenderFetchedSVG
        let hasRenderedVideo = shouldRenderFetchedVideo || hasRenderableVideoAttachment
        let hasImageReadBoilerplate = NativeExpandedReadMediaParser.containsImageReadBoilerplate(displayText)
        let hasVideoReadBoilerplate = NativeExpandedReadMediaParser.containsVideoReadBoilerplate(displayText)
        if hasRenderedImage {
            displayText = NativeExpandedReadMediaParser.removingRedundantImageReadBoilerplate(from: displayText)
        }
        if hasRenderedVideo {
            displayText = NativeExpandedReadMediaParser.removingRedundantVideoReadBoilerplate(from: displayText)
        }

        let isVoiceMessage = filePath == "Voice message"
        if isVoiceMessage, let clip = parsed.audio.first {
            let row = NativeAudioMessageView()
            row.apply(
                id: "expanded-voice-\(clip.base64.prefix(24))",
                message: displayText,
                base64: clip.base64,
                mimeType: clip.mimeType,
                playbackBehavior: nil,
                audioPlayer: audioPlayer,
                palette: palette
            )
            rootStack.addArrangedSubview(row)
            return
        }

        let previewStack = makeVerticalStack()
        let sourceView = svgSourceText.map { makeSourceCard(source: $0, palette: palette) }
        let usesSVGToggle = sourceView != nil && hasRenderedImage
        let contentStack: UIStackView
        if usesSVGToggle {
            configureSVGModeControl(palette: palette)
            rootStack.addArrangedSubview(svgModeControl)
            rootStack.addArrangedSubview(previewStack)
            if let sourceView {
                rootStack.addArrangedSubview(sourceView)
                svgSourceToggleView = sourceView
            }
            svgPreviewToggleView = previewStack
            contentStack = previewStack
        } else {
            contentStack = rootStack
        }

        if let filePath, !filePath.isEmpty, !(hasRenderedImage && hasImageReadBoilerplate), !(hasRenderedVideo && hasVideoReadBoilerplate) {
            let pathLabel = UILabel()
            pathLabel.font = AppFont.monoSmall
            pathLabel.textColor = palette.ui.comment
            pathLabel.numberOfLines = 1
            pathLabel.lineBreakMode = .byTruncatingMiddle
            pathLabel.text = filePath.shortenedPath
            contentStack.addArrangedSubview(pathLabel)
        }

        if !displayText.isEmpty {
            let textLabel = UILabel()
            textLabel.font = AppFont.monoMedium
            textLabel.textColor = isError ? palette.red : palette.fg
            textLabel.numberOfLines = 0
            textLabel.text = String(displayText.prefix(3_000))
            contentStack.addArrangedSubview(makeCardView(contentView: textLabel, palette: palette))
        }

        let totalImageCount = displayImages.count + imageAttachments.count + (shouldRenderFetchedSVG ? 1 : 0)
        if totalImageCount > 0 {
            if totalImageCount > 1 || !displayText.isEmpty {
                let countLabel = UILabel()
                countLabel.font = AppFont.monoSmallSemibold
                countLabel.textColor = palette.ui.comment
                countLabel.text = totalImageCount == 1 ? "Image" : "Images (\(totalImageCount))"
                contentStack.addArrangedSubview(countLabel)
            }

            var renderedCount = 0
            if shouldRenderFetchedSVG, let filePath {
                let imageView = NativeExpandedInlineImageView(maxPixelSize: maxInlineImagePixelSize)
                imageView.apply(filePath: filePath, mimeType: "image/svg+xml", fetcher: media.fetchSessionFile)
                contentStack.addArrangedSubview(imageView)
                renderedCount += 1
            }
            for image in displayImages.prefix(6 - renderedCount) {
                let imageView = NativeExpandedInlineImageView(maxPixelSize: maxInlineImagePixelSize)
                imageView.apply(base64: image.base64, mimeType: image.mimeType)
                contentStack.addArrangedSubview(imageView)
                renderedCount += 1
            }
            if renderedCount < 6 {
                for attachment in imageAttachments.prefix(6 - renderedCount) {
                    let imageView = NativeExpandedInlineImageView(maxPixelSize: maxInlineImagePixelSize)
                    imageView.apply(attachment: attachment, fetcher: media.fetchAttachment, reconnect: attachmentReconnect)
                    contentStack.addArrangedSubview(imageView)
                    renderedCount += 1
                }
            }
            if totalImageCount > renderedCount {
                let more = UILabel()
                more.font = AppFont.monoSmall
                more.textColor = palette.ui.comment
                more.text = "+\(totalImageCount - renderedCount) more image attachment(s)"
                contentStack.addArrangedSubview(more)
            }
        }

        let totalVideoCount = videoAttachments.count + (shouldRenderFetchedVideo ? 1 : 0)
        if totalVideoCount > 0 {
            let countLabel = UILabel()
            countLabel.font = AppFont.monoSmallSemibold
            countLabel.textColor = palette.ui.comment
            countLabel.text = totalVideoCount == 1 ? "Video" : "Videos (\(totalVideoCount))"
            contentStack.addArrangedSubview(countLabel)

            var renderedCount = 0
            if shouldRenderFetchedVideo, let filePath {
                let row = NativeExpandedVideoAttachmentView()
                let pathExtension = (filePath as NSString).pathExtension
                let mimeType = MediaMimeType.videoMimeType(forPathExtension: pathExtension)
                row.apply(
                    id: "expanded-video-file-\(filePath)",
                    title: filePath.shortenedPath,
                    subtitle: NativeExpandedVideoAttachmentView.subtitle(mimeType: mimeType, sizeBytes: nil),
                    mimeType: mimeType,
                    sourceFileExtension: pathExtension,
                    mediaSourceProvider: media.makeSessionFileMediaSource.map { provider in { try await provider(filePath) } },
                    sessionId: sessionId,
                    palette: palette
                )
                contentStack.addArrangedSubview(row)
                renderedCount += 1
            }

            if renderedCount < 6, media.makeAttachmentMediaSource != nil {
                for attachment in videoAttachments.prefix(6 - renderedCount) {
                    let row = NativeExpandedVideoAttachmentView()
                    let sourceFileExtension = attachment.fileName.map { ($0 as NSString).pathExtension }
                    row.apply(
                        id: "expanded-video-attachment-\(attachment.id)",
                        title: attachment.fileName?.isEmpty == false ? attachment.fileName ?? "Video" : "Video attachment",
                        subtitle: NativeExpandedVideoAttachmentView.subtitle(
                            mimeType: attachment.mimeType,
                            sizeBytes: attachment.sizeBytes
                        ),
                        mimeType: attachment.mimeType,
                        sourceFileExtension: sourceFileExtension,
                        mediaSourceProvider: media.makeAttachmentMediaSource.map { provider in
                            { try await provider(attachment.id, attachment.mimeType, sourceFileExtension) }
                        },
                        sessionId: sessionId,
                        palette: palette
                    )
                    contentStack.addArrangedSubview(row)
                    renderedCount += 1
                }
            }

            if totalVideoCount > renderedCount {
                let more = UILabel()
                more.font = AppFont.monoSmall
                more.textColor = palette.ui.comment
                more.text = "+\(totalVideoCount - renderedCount) more video attachment(s)"
                contentStack.addArrangedSubview(more)
            }
        }

        if !parsed.audio.isEmpty {
            let countLabel = UILabel()
            countLabel.font = AppFont.monoSmallSemibold
            countLabel.textColor = palette.ui.comment
            countLabel.text = "Audio (\(parsed.audio.count))"
            contentStack.addArrangedSubview(countLabel)

            for (index, clip) in parsed.audio.prefix(6).enumerated() {
                let row = NativeExpandedAudioAttachmentView()
                row.apply(
                    id: "expanded-audio-\(index)-\(clip.base64.prefix(24))",
                    title: filePath?.isEmpty == false ? filePath ?? "Audio" : "Audio clip \(index + 1)",
                    base64: clip.base64,
                    mimeType: clip.mimeType,
                    audioPlayer: audioPlayer,
                    palette: palette,
                    compact: false
                )
                contentStack.addArrangedSubview(row)
            }
            if parsed.audio.count > 6 {
                let more = UILabel()
                more.font = AppFont.monoSmall
                more.textColor = palette.ui.comment
                more.text = "+\(parsed.audio.count - 6) more audio attachment(s)"
                contentStack.addArrangedSubview(more)
            }
        }

        if displayText.isEmpty && displayImages.isEmpty && imageAttachments.isEmpty && videoAttachments.isEmpty && parsed.audio.isEmpty && !shouldRenderFetchedSVG && !shouldRenderFetchedVideo {
            let empty = UILabel()
            empty.font = AppFont.monoMedium
            empty.textColor = palette.ui.comment
            empty.numberOfLines = 0
            empty.text = "No readable media output"
            contentStack.addArrangedSubview(makeCardView(contentView: empty, palette: palette))
        }

        updateSVGToggleVisibility()
    }

    private func setupViews() {
        backgroundColor = .clear

        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.axis = .vertical
        rootStack.alignment = .fill
        rootStack.spacing = 8

        svgModeControl.selectedSegmentIndex = 0
        svgModeControl.addTarget(self, action: #selector(svgModeChanged), for: .valueChanged)

        addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])
    }

    private func makeVerticalStack() -> UIStackView {
        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 8
        return stack
    }

    private func configureSVGModeControl(palette: ThemePalette) {
        svgModeControl.selectedSegmentIndex = svgDisplayMode == .preview ? 0 : 1
        svgModeControl.selectedSegmentTintColor = palette.ui.bgHighlight
        svgModeControl.backgroundColor = palette.ui.bgDark
        svgModeControl.setTitleTextAttributes([
            .foregroundColor: palette.ui.comment,
            .font: AppFont.monoSmallSemibold,
        ], for: .normal)
        svgModeControl.setTitleTextAttributes([
            .foregroundColor: palette.ui.fg,
            .font: AppFont.monoSmallSemibold,
        ], for: .selected)
    }

    private func makeSourceCard(source: String, palette: ThemePalette) -> UIView {
        let label = UILabel()
        label.font = AppFont.monoSmall
        label.textColor = palette.ui.fg
        label.numberOfLines = 0
        label.lineBreakMode = .byCharWrapping
        label.text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return makeCardView(contentView: label, palette: palette)
    }

    @objc private func svgModeChanged() {
        svgDisplayMode = svgModeControl.selectedSegmentIndex == 1 ? .source : .preview
        updateSVGToggleVisibility()
        setNeedsLayout()
        ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    private func updateSVGToggleVisibility() {
        svgModeControl.selectedSegmentIndex = svgDisplayMode == .preview ? 0 : 1
        svgPreviewToggleView?.isHidden = svgDisplayMode == .source
        svgSourceToggleView?.isHidden = svgDisplayMode == .preview
    }

    private func makeCardView(contentView: UIView, palette: ThemePalette) -> UIView {
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = palette.ui.bgDark
        container.layer.cornerRadius = 8
        container.layer.borderWidth = 1
        container.layer.borderColor = palette.ui.comment.withAlphaComponent(0.25).cgColor

        contentView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(contentView)

        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            contentView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            contentView.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            contentView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
        ])

        return container
    }

    private func clearRows() {
        svgPreviewToggleView = nil
        svgSourceToggleView = nil
        for view in rootStack.arrangedSubviews {
            rootStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }
}

@MainActor
private func configureExpandedMediaAttachmentRow(
    owner: UIView,
    container: UIView,
    rootStack: UIStackView,
    iconView: UIImageView,
    labelsStack: UIStackView,
    titleLabel: UILabel,
    subtitleLabel: UILabel,
    playButton: UIButton,
    spinner: UIActivityIndicatorView,
    playAction: Selector
) {
    owner.translatesAutoresizingMaskIntoConstraints = false
    container.translatesAutoresizingMaskIntoConstraints = false
    container.layer.cornerRadius = 8
    container.layer.borderWidth = 1

    rootStack.translatesAutoresizingMaskIntoConstraints = false
    rootStack.axis = .horizontal
    rootStack.alignment = .center
    rootStack.spacing = 10

    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconView.contentMode = .scaleAspectFit

    labelsStack.translatesAutoresizingMaskIntoConstraints = false
    labelsStack.axis = .vertical
    labelsStack.alignment = .leading
    labelsStack.spacing = 2

    titleLabel.font = AppFont.monoMedium
    titleLabel.numberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingMiddle
    subtitleLabel.font = AppFont.monoSmall
    subtitleLabel.numberOfLines = 1
    subtitleLabel.lineBreakMode = .byTruncatingTail

    playButton.translatesAutoresizingMaskIntoConstraints = false
    playButton.addTarget(owner, action: playAction, for: .touchUpInside)
    spinner.translatesAutoresizingMaskIntoConstraints = false
    spinner.hidesWhenStopped = true

    owner.addSubview(container)
    container.addSubview(rootStack)
    playButton.addSubview(spinner)
    labelsStack.addArrangedSubview(titleLabel)
    labelsStack.addArrangedSubview(subtitleLabel)
    rootStack.addArrangedSubview(iconView)
    rootStack.addArrangedSubview(labelsStack)
    rootStack.addArrangedSubview(UIView())
    rootStack.addArrangedSubview(playButton)

    NSLayoutConstraint.activate([
        container.leadingAnchor.constraint(equalTo: owner.leadingAnchor),
        container.trailingAnchor.constraint(equalTo: owner.trailingAnchor),
        container.topAnchor.constraint(equalTo: owner.topAnchor),
        container.bottomAnchor.constraint(equalTo: owner.bottomAnchor),
        rootStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
        rootStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
        rootStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
        rootStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        iconView.widthAnchor.constraint(equalToConstant: 16),
        iconView.heightAnchor.constraint(equalToConstant: 16),
        playButton.widthAnchor.constraint(equalToConstant: 36),
        playButton.heightAnchor.constraint(equalToConstant: 36),
        spinner.centerXAnchor.constraint(equalTo: playButton.centerXAnchor),
        spinner.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
    ])
}

@MainActor
final class NativeExpandedAudioAttachmentView: UIView {
    private static let maxDecodedBytes = 10 * 1024 * 1024

    private let container = UIView()
    private let rootStack = UIStackView()
    private let iconView = UIImageView(image: UIImage(systemName: "waveform"))
    private let labelsStack = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let playButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var id: String?
    private var fileURL: URL?
    private var audioPlayer: AudioPlayerService?
    private var decodeTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        decodeTask?.cancel()
    }

    /// UIKit tracks the `AudioPlayerService` reads in `updateButton` and re-runs this on change.
    override func updateProperties() {
        super.updateProperties()
        updateButton(palette: ThemeRuntimeState.currentPalette())
    }

    func apply(
        id: String,
        title: String,
        base64: String,
        mimeType: String?,
        audioPlayer: AudioPlayerService?,
        palette: ThemePalette,
        compact: Bool = false
    ) {
        self.id = id
        self.audioPlayer = audioPlayer
        self.fileURL = nil
        // A new player instance needs fresh tracking in `updateProperties()`.
        setNeedsUpdateProperties()

        titleLabel.text = title
        titleLabel.textColor = palette.ui.fg
        titleLabel.numberOfLines = compact ? 0 : 1
        titleLabel.lineBreakMode = compact ? .byWordWrapping : .byTruncatingMiddle
        subtitleLabel.isHidden = compact
        subtitleLabel.textColor = palette.ui.comment
        iconView.tintColor = palette.ui.purple
        spinner.color = palette.ui.purple
        container.backgroundColor = palette.ui.bgDark
        container.layer.borderColor = palette.ui.comment.withAlphaComponent(0.25).cgColor

        guard mimeType?.lowercased() == "audio/wav" else {
            subtitleLabel.text = "Unsupported audio type: \(mimeType ?? "audio/unknown")"
            playButton.isEnabled = false
            updateButton(palette: palette)
            return
        }

        subtitleLabel.text = "Preparing WAV…"
        playButton.isEnabled = false
        updateButton(palette: palette)
        decodeTask?.cancel()
        let hasAudioPlayer = audioPlayer != nil
        let maxDecodedBytes = Self.maxDecodedBytes
        decodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            // The payload can be megabytes: strip, size-check, and decode off the main thread.
            let result = Result {
                try ToolAudioAttachmentCache.cachedWAV(
                    base64: base64.filter { !$0.isWhitespace },
                    maxDecodedBytes: maxDecodedBytes
                )
            }
            await MainActor.run { [weak self] in
                guard let self, self.id == id else { return }
                switch result {
                case .success(let wav):
                    self.fileURL = wav.url
                    self.subtitleLabel.text = compact ? nil : "WAV • \(ToolCallFormatting.formatBytes(wav.byteCount))"
                    self.playButton.isEnabled = hasAudioPlayer
                case .failure(let error) where error as? ToolAudioAttachmentCache.Failure == .overLimit:
                    self.subtitleLabel.text = "Audio is over 10 MB and was not decoded"
                    self.playButton.isEnabled = false
                case .failure:
                    self.subtitleLabel.text = "Unable to decode WAV payload"
                    self.playButton.isEnabled = false
                }
                self.updateButton(palette: palette)
                ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
            }
        }
    }

    private func setupViews() {
        configureExpandedMediaAttachmentRow(
            owner: self,
            container: container,
            rootStack: rootStack,
            iconView: iconView,
            labelsStack: labelsStack,
            titleLabel: titleLabel,
            subtitleLabel: subtitleLabel,
            playButton: playButton,
            spinner: spinner,
            playAction: #selector(togglePlayback)
        )
    }

    private func updateButton(palette: ThemePalette) {
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        playButton.setPreferredSymbolConfiguration(symbolConfig, forImageIn: .normal)
        guard let id else { return }

        if audioPlayer?.loadingItemID == id {
            playButton.setImage(nil, for: .normal)
            spinner.startAnimating()
        } else if audioPlayer?.playingItemID == id {
            spinner.stopAnimating()
            playButton.setImage(UIImage(systemName: "stop.fill"), for: .normal)
        } else {
            spinner.stopAnimating()
            playButton.setImage(UIImage(systemName: "play.fill"), for: .normal)
        }
        playButton.tintColor = audioPlayer?.playingItemID == id ? palette.ui.purple : palette.ui.comment
    }

    @objc private func togglePlayback() {
        guard let id, let fileURL, let audioPlayer else { return }
        audioPlayer.toggleFilePlayback(fileURL: fileURL, itemID: id)
        updateButton(palette: ThemeRuntimeState.currentPalette())
    }
}

@MainActor
final class NativeExpandedVideoAttachmentView: UIView {
    private let container = UIView()
    private let rootStack = UIStackView()
    private let iconView = UIImageView(image: UIImage(systemName: "film"))
    private let labelsStack = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let playButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var id: String?
    private var mimeType: String?
    private var sourceFileExtension: String?
    private var mediaSourceProvider: (() async throws -> AuthenticatedMediaSource)?
    private var sessionId: String?
    private var fetchTask: Task<Void, Never>?
    private var lastError: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        fetchTask?.cancel()
    }

    func apply(
        id: String,
        title: String,
        subtitle: String,
        mimeType: String?,
        sourceFileExtension: String?,
        mediaSourceProvider: (() async throws -> AuthenticatedMediaSource)?,
        sessionId: String? = nil,
        palette: ThemePalette
    ) {
        if self.id != id {
            fetchTask?.cancel()
            lastError = nil
        }

        self.id = id
        self.mimeType = mimeType
        self.sourceFileExtension = sourceFileExtension
        self.mediaSourceProvider = mediaSourceProvider
        self.sessionId = sessionId

        accessibilityIdentifier = "toolRow.videoAttachment"
        titleLabel.accessibilityIdentifier = "toolRow.videoAttachment.title"
        subtitleLabel.accessibilityIdentifier = "toolRow.videoAttachment.subtitle"
        playButton.accessibilityIdentifier = "toolRow.videoAttachment.play"
        titleLabel.text = title
        titleLabel.textColor = palette.ui.fg
        subtitleLabel.text = lastError ?? subtitle
        subtitleLabel.textColor = lastError == nil ? palette.ui.comment : palette.ui.red
        iconView.tintColor = palette.ui.blue
        spinner.color = palette.ui.blue
        container.backgroundColor = palette.ui.bgDark
        container.layer.borderColor = palette.ui.comment.withAlphaComponent(0.25).cgColor
        playButton.isEnabled = mediaSourceProvider != nil
        updateButton(palette: palette, isLoading: fetchTask != nil)
    }

    static func subtitle(mimeType: String?, sizeBytes: Int?) -> String {
        let type = mimeType?.isEmpty == false ? mimeType ?? "video/unknown" : "video/unknown"
        guard let sizeBytes else { return type }
        return "\(type) • \(ToolCallFormatting.formatBytes(sizeBytes))"
    }

    private func setupViews() {
        configureExpandedMediaAttachmentRow(
            owner: self,
            container: container,
            rootStack: rootStack,
            iconView: iconView,
            labelsStack: labelsStack,
            titleLabel: titleLabel,
            subtitleLabel: subtitleLabel,
            playButton: playButton,
            spinner: spinner,
            playAction: #selector(playVideo)
        )
    }

    private func updateButton(palette: ThemePalette, isLoading: Bool) {
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        playButton.setPreferredSymbolConfiguration(symbolConfig, forImageIn: .normal)
        if isLoading {
            playButton.setImage(nil, for: .normal)
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
            playButton.setImage(UIImage(systemName: "play.fill"), for: .normal)
        }
        playButton.tintColor = playButton.isEnabled ? palette.ui.blue : palette.ui.comment
    }

    @objc private func playVideo() {
        guard let id, let mediaSourceProvider else { return }

        fetchTask?.cancel()
        lastError = nil
        let playStartedNs = DispatchTime.now().uptimeNanoseconds
        updateButton(palette: ThemeRuntimeState.currentPalette(), isLoading: true)
        fetchTask = Task { [weak self] in
            do {
                let source = try await mediaSourceProvider()
                await MainActor.run { [weak self] in
                    guard let self, self.id == id else { return }
                    self.fetchTask = nil
                    self.updateButton(palette: ThemeRuntimeState.currentPalette(), isLoading: false)
                    self.presentVideo(source, startedNs: playStartedNs)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.id == id else { return }
                    self.fetchTask = nil
                    self.lastError = error.localizedDescription
                    self.subtitleLabel.text = error.localizedDescription
                    self.subtitleLabel.textColor = ThemeRuntimeState.currentPalette().red
                    self.recordSourceError(error)
                    self.updateButton(palette: ThemeRuntimeState.currentPalette(), isLoading: false)
                }
            }
        }
    }

    private func presentVideo(_ source: AuthenticatedMediaSource, startedNs: UInt64) {
        if ChatReaderOpenLookup.open(
            .video(
                ChatReaderVideoContent(
                    source: source,
                    telemetrySource: "tool_video_attachment",
                    telemetrySessionId: sessionId,
                    startedNs: startedNs
                )
            ),
            from: self
        ) {
            return
        }
        guard let presenter = nearestViewController else { return }
        SystemVideoPlaybackPresenter.present(
            source: source,
            from: presenter,
            telemetrySource: "tool_video_attachment",
            telemetrySessionId: sessionId,
            startedNs: startedNs
        )
    }

    private func recordSourceError(_ error: Error) {
        let kind = MediaPlaybackTelemetry.mediaKind(mimeType: mimeType, sourceFileExtension: sourceFileExtension)
        MediaPlaybackTelemetry.recordError(
            kind: kind,
            source: "tool_video_attachment",
            phase: .source,
            error: error,
            sessionId: sessionId
        )
        MediaPlaybackTelemetry.logError(
            kind: kind,
            source: "tool_video_attachment",
            mode: "fullscreen",
            phase: "source",
            error: error,
            message: "Video source unavailable"
        )
    }
}

private enum ToolAudioAttachmentCache {
    enum Failure: Error { case overLimit }

    static func cachedWAV(base64: String, maxDecodedBytes: Int) throws -> (url: URL, byteCount: Int) {
        let estimatedBytes = max(0, (base64.count * 3) / 4 - base64.suffix(2).filter { $0 == "=" }.count)
        guard estimatedBytes <= maxDecodedBytes else { throw Failure.overLimit }
        let digest = SHA256.hash(data: Data(base64.utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = try cacheDirectory()
        let fileURL = directory.appendingPathComponent("tool-audio-\(digest).wav")
        if let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attributes[.size] as? Int {
            return (fileURL, size)
        }
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), data.count <= maxDecodedBytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try data.write(to: fileURL, options: .atomic)
        return (fileURL, data.count)
    }

    private static func cacheDirectory() throws -> URL {
        let directory = AppLibrary.caches().appendingPathComponent("OppiToolAudio", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

@MainActor
private enum ToolImageAttachmentDataCache {
    private static let maxCachedEntryBytes = 8 * 1024 * 1024
    private static let maxCachedBytes = 32 * 1024 * 1024
    private static let maxCachedEntries = 32

    private static var cachedData: [String: Data] = [:]
    private static var cacheOrder: [String] = []
    private static var cachedBytes = 0
    private static var inFlight: [String: Task<Data, Error>] = [:]

    #if DEBUG
    static func resetForTesting() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        cachedData.removeAll()
        cacheOrder.removeAll()
        cachedBytes = 0
    }
    #endif

    static func key(for attachment: ToolPresentationBuilder.ToolMediaAttachment) -> String {
        [
            attachment.id,
            attachment.mimeType,
            attachment.fileName ?? "",
            attachment.sizeBytes.map(String.init) ?? "",
            attachment.sha256 ?? "",
        ].joined(separator: "|")
    }

    static func data(
        for key: String,
        fetch: @escaping () async throws -> Data
    ) async throws -> Data {
        if let data = cachedData[key] {
            touch(key)
            return data
        }
        if let task = inFlight[key] {
            return try await task.value
        }

        let task = Task<Data, Error> {
            do {
                let data = try await fetch()
                store(data, for: key)
                return data
            } catch {
                removeInFlight(for: key)
                throw error
            }
        }
        inFlight[key] = task
        return try await task.value
    }

    private static func store(_ data: Data, for key: String) {
        inFlight[key] = nil
        guard data.count <= maxCachedEntryBytes else { return }

        if let existing = cachedData[key] {
            cachedBytes -= existing.count
        } else {
            cacheOrder.append(key)
        }
        cachedData[key] = data
        cachedBytes += data.count
        touch(key)
        pruneIfNeeded()
    }

    private static func removeInFlight(for key: String) {
        inFlight[key] = nil
    }

    private static func touch(_ key: String) {
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
    }

    private static func pruneIfNeeded() {
        while cachedBytes > maxCachedBytes || cacheOrder.count > maxCachedEntries {
            guard !cacheOrder.isEmpty else { return }
            let key = cacheOrder.removeFirst()
            if let data = cachedData.removeValue(forKey: key) {
                cachedBytes -= data.count
            }
        }
    }
}

final class NativeExpandedInlineImageView: UIView {
    private static let minPreviewHeight = ImageViewportSizing.defaultPlaceholderHeight

    private enum AttachmentDataValidationError: Error {
        case sizeMismatch(expected: Int, actual: Int)
        case checksumMismatch(expected: String, actual: String)
    }

    private let imageView = UIImageView()
    private let placeholder = UIActivityIndicatorView(style: .medium)
    private let failureLabel = UILabel()
    private let overflowLabel = UILabel()
    private var heightConstraint: NSLayoutConstraint?
    private var naturalHeightToWidthRatio: CGFloat?
    private var decodeTask: Task<Void, Never>?
    private var decodedKey: String?
    private let maxPixelSize: CGFloat
    private var previewData: Data?
    private var previewMimeType: String?

    init(maxPixelSize: CGFloat) {
        self.maxPixelSize = maxPixelSize
        super.init(frame: .zero)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        decodeTask?.cancel()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updatePreviewHeightIfNeeded()
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        if let naturalHeightToWidthRatio, targetSize.width > 0 {
            let height = targetPreviewHeight(forWidth: targetSize.width, ratio: naturalHeightToWidthRatio)
            return CGSize(width: targetSize.width, height: height)
        }

        return super.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: horizontalFittingPriority,
            verticalFittingPriority: verticalFittingPriority
        )
    }

    /// The web renderer for SVG and other web-rendered images, built on first
    /// use: a WKWebView with its own data store costs milliseconds of main-thread
    /// time (far more on WebKit's first start), and raster rows never show it.
    private var animatedImageView: AnimatedImageWebContainerView?
    private let animatedRasterPlayback = InlineAnimatedRasterPlayback()

    private static func validateAttachmentData(
        _ data: Data,
        attachment: ToolPresentationBuilder.ToolMediaAttachment
    ) throws {
        if let expectedSize = attachment.sizeBytes, expectedSize >= 0, data.count != expectedSize {
            throw AttachmentDataValidationError.sizeMismatch(expected: expectedSize, actual: data.count)
        }

        let expectedHash = attachment.sha256?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let sha256HexCharacters = CharacterSet(charactersIn: "0123456789abcdef")
        if let expectedHash,
           expectedHash.count == 64,
           expectedHash.unicodeScalars.allSatisfy({ sha256HexCharacters.contains($0) }) {
            let actualHash = SHA256.hash(data: data)
                .map { String(format: "%02x", $0) }
                .joined()
            guard actualHash == expectedHash else {
                throw AttachmentDataValidationError.checksumMismatch(
                    expected: expectedHash,
                    actual: actualHash
                )
            }
        }
    }

    func apply(base64: String, mimeType: String?) {
        let key = ImageDecodeCache.decodeKey(for: base64, maxPixelSize: maxPixelSize)
        guard key != decodedKey else { return }
        decodedKey = key
        prepareForDecode()

        let maxPixelSize = self.maxPixelSize
        decodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
                await MainActor.run { [weak self] in
                    guard let self, self.decodedKey == key else { return }
                    self.applyDecodedImage(nil)
                }
                return
            }
            await self?.applyFetchedImageData(data, mimeType: mimeType, key: key, maxPixelSize: maxPixelSize)
        }
    }

    /// Fetches a stored image attachment. With `reconnect`, a fetch that failed because
    /// the app had no server client yet or could not reach the server runs once more on
    /// each later route commit, while this view still shows the attachment; the failure
    /// state stays up until the image arrives. A new apply or deinit cancels the wait.
    func apply(
        attachment: ToolPresentationBuilder.ToolMediaAttachment,
        fetcher: ((String) async throws -> Data)?,
        reconnect: ContentReconnectSignal? = nil
    ) {
        let key = "attachment:\(attachment.id):\(attachment.mimeType):\(attachment.sizeBytes ?? 0):\(attachment.sha256 ?? ""):\(attachment.width ?? 0)x\(attachment.height ?? 0):fetcher=\(fetcher != nil)"
        guard key != decodedKey else { return }
        decodedKey = key

        if let width = attachment.width, let height = attachment.height {
            naturalHeightToWidthRatio = ImageViewportSizing.validatedHeightToWidthRatio(
                width: CGFloat(width),
                height: CGFloat(height)
            )
            updatePreviewHeightIfNeeded()
        } else {
            naturalHeightToWidthRatio = nil
        }
        prepareForDecode()

        guard let fetcher else {
            ClientLog.warning("Network", "Tool image attachment fetcher unavailable", metadata: [
                "attachmentIdPrefix": String(attachment.id.prefix(12)),
                "mimeType": attachment.mimeType,
            ], flush: true)
            applyDecodedImage(nil)
            return
        }

        let maxPixelSize = self.maxPixelSize
        let attachmentCacheKey = ToolImageAttachmentDataCache.key(for: attachment)
        // The task holds the view weakly across every await (including the reconnect
        // wait), so a reused or replaced row frees the view and deinit cancels the task.
        decodeTask = Task { [weak self] in
            let attachmentIdPrefix = String(attachment.id.prefix(12))
            var attempt = 1
            while true {
                let routeMark = reconnect?.mark()
                ClientLog.info("Network", "Tool image attachment fetch started", metadata: [
                    "attachmentIdPrefix": attachmentIdPrefix,
                    "attempt": String(attempt),
                    "mimeType": attachment.mimeType,
                ])
                do {
                    let data = try await ToolImageAttachmentDataCache.data(for: attachmentCacheKey) {
                        let fetchedData = try await fetcher(attachment.id)
                        try Self.validateAttachmentData(fetchedData, attachment: attachment)
                        return fetchedData
                    }
                    try Self.validateAttachmentData(data, attachment: attachment)
                    ClientLog.info("Network", "Tool image attachment fetch completed", metadata: [
                        "attachmentIdPrefix": attachmentIdPrefix,
                        "attempt": String(attempt),
                        "bytes": String(data.count),
                        "mimeType": attachment.mimeType,
                    ])
                    await self?.applyFetchedImageData(data, mimeType: attachment.mimeType, key: key, maxPixelSize: maxPixelSize)
                    return
                } catch {
                    var metadata = ClientLog.networkErrorMetadata(error)
                    metadata["attachmentIdPrefix"] = attachmentIdPrefix
                    metadata["attempt"] = String(attempt)
                    metadata["mimeType"] = attachment.mimeType
                    ClientLog.error(
                        "Network",
                        "Tool image attachment fetch failed",
                        metadata: metadata,
                        flush: true
                    )
                    guard let view = self, view.decodedKey == key else { return }
                    view.decodedKey = nil
                    view.applyDecodedImage(nil)
                    // Retry only what the next route can get past: the not-ready 503,
                    // an unreachable server, or a server-side failure. A 404,
                    // validation failure, or bad data stays failed.
                    guard reconnect != nil,
                          !Task.isCancelled,
                          ServerRouteFailure.isTransient(error) else { return }
                }
                // One refetch per route commit: the mark names the route this attempt
                // used, so a failure on the new route waits for the one after it.
                guard let reconnect, let routeMark else { return }
                await reconnect.waitForRoute(after: routeMark)
                guard let view = self, !Task.isCancelled else { return }
                view.decodedKey = key
                attempt += 1
            }
        }
    }

    func apply(
        filePath: String,
        mimeType: String?,
        fetcher: ((String) async throws -> Data)?
    ) {
        let key = "file:\(filePath):\(mimeType ?? "image/unknown"):fetcher=\(fetcher != nil)"
        guard key != decodedKey else { return }
        decodedKey = key
        naturalHeightToWidthRatio = nil
        prepareForDecode()

        guard let fetcher else {
            applyDecodedImage(nil)
            return
        }

        let maxPixelSize = self.maxPixelSize
        decodeTask = Task { [weak self] in
            do {
                let data = try await fetcher(filePath)
                await self?.applyFetchedImageData(data, mimeType: mimeType, key: key, maxPixelSize: maxPixelSize)
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.decodedKey == key else { return }
                    self.applyDecodedImage(nil)
                }
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            animatedRasterPlayback.stop()
            return
        }
        if animatedImageView?.isHidden ?? true, let data = previewData {
            animatedRasterPlayback.start(data: data, imageView: imageView, maxPixelSize: maxPixelSize)
        }
    }

    private func prepareForDecode() {
        decodeTask?.cancel()
        animatedRasterPlayback.stop()
        imageView.image = nil
        imageView.isHidden = false
        animatedImageView?.isHidden = true
        placeholder.isHidden = false
        placeholder.startAnimating()
        failureLabel.isHidden = true
        overflowLabel.isHidden = true
        accessibilityLabel = "Image preview"
        accessibilityValue = "Loading"
        previewMimeType = nil
        previewData = nil
    }

    private func applyFetchedImageData(
        _ data: Data,
        mimeType: String?,
        key: String,
        maxPixelSize: CGFloat
    ) async {
        let info = ImageMediaInspector.inspect(data: data, mimeType: mimeType)
        guard MediaMimeType.isCompleteImageData(data, mimeType: info.normalizedMimeType ?? mimeType) else {
            await MainActor.run { [weak self] in
                guard let self, self.decodedKey == key else { return }
                self.decodedKey = nil
                self.applyDecodedImage(nil)
            }
            return
        }
        if info.prefersWebRenderer {
            let normalizedMimeType = MediaMimeType.safeImageMimeType(info.normalizedMimeType, fallback: "image/svg+xml")
            let dataURLString = "data:\(normalizedMimeType);base64,\(data.base64EncodedString())"
            let aspectRatio = info.aspectRatio ?? MediaMimeType.extractSVGViewBoxAspectRatio(data)
            await MainActor.run { [weak self] in
                guard let self, self.decodedKey == key else { return }
                self.animatedRasterPlayback.stop()
                self.applyAnimatedImage(
                    dataURLString: dataURLString,
                    aspectRatio: aspectRatio,
                    data: data,
                    mimeType: normalizedMimeType
                )
            }
            return
        }
        if info.isAnimated {
            let normalizedMimeType = MediaMimeType.safeImageMimeType(info.normalizedMimeType, fallback: "image/gif")
            let aspectRatio = info.aspectRatio
            await MainActor.run { [weak self] in
                guard let self, self.decodedKey == key else { return }
                self.applyAnimatedRaster(
                    data: data,
                    mimeType: normalizedMimeType,
                    aspectRatio: aspectRatio
                )
            }
            return
        }

        let image = ImageMediaInspector.downsampledImage(data: data, maxPixelSize: maxPixelSize)
        await MainActor.run { [weak self] in
            guard let self, self.decodedKey == key else { return }
            self.applyDecodedImage(image)
        }
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        accessibilityIdentifier = "toolRow.readMedia.imageViewport"
        accessibilityLabel = "Image preview"
        isAccessibilityElement = true
        backgroundColor = .clear
        clipsToBounds = true

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.isUserInteractionEnabled = true
        addSubview(imageView)

        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)

        failureLabel.translatesAutoresizingMaskIntoConstraints = false
        failureLabel.text = "Image unavailable"
        failureLabel.font = AppFont.monoSmall
        failureLabel.textColor = UIColor.themeComment
        failureLabel.textAlignment = .center
        failureLabel.isHidden = true
        addSubview(failureLabel)

        overflowLabel.translatesAutoresizingMaskIntoConstraints = false
        overflowLabel.text = "Tap to open full image"
        overflowLabel.font = AppFont.monoSmall
        overflowLabel.textColor = UIColor.themeFg
        overflowLabel.backgroundColor = UIColor.themeSurfaceFill(.opaqueCard)
        overflowLabel.layer.cornerRadius = 6
        overflowLabel.layer.masksToBounds = true
        overflowLabel.textAlignment = .center
        overflowLabel.isHidden = true
        addSubview(overflowLabel)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            failureLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            failureLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            overflowLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            overflowLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            overflowLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
            overflowLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 140),
        ])

        let heightConstraint = heightAnchor.constraint(equalToConstant: Self.minPreviewHeight)
        heightConstraint.isActive = true
        self.heightConstraint = heightConstraint

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        imageView.addGestureRecognizer(tap)
    }

    private func makeAnimatedImageViewIfNeeded() -> AnimatedImageWebContainerView {
        if let animatedImageView { return animatedImageView }
        let view = AnimatedImageWebContainerView()
        view.translatesAutoresizingMaskIntoConstraints = false
        // Directly above the raster image view, below the spinner and labels.
        insertSubview(view, aboveSubview: imageView)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        let animatedTap = UITapGestureRecognizer(target: self, action: #selector(handleAnimatedImageTap))
        animatedTap.numberOfTapsRequired = 1
        view.addGestureRecognizer(animatedTap)
        view.isUserInteractionEnabled = true
        animatedImageView = view
        return view
    }

    private func updatePreviewHeightIfNeeded() {
        guard let naturalHeightToWidthRatio else {
            heightConstraint?.constant = Self.minPreviewHeight
            overflowLabel.isHidden = true
            return
        }

        let availableWidth = bounds.width > 1
            ? bounds.width
            : ((superview?.bounds.width).flatMap { $0 > 0 ? $0 : nil } ?? 375)
        let width = max(1, availableWidth)
        let naturalHeight = ImageViewportSizing.naturalHeight(
            forWidth: width,
            heightToWidthRatio: naturalHeightToWidthRatio
        )
        let targetHeight = targetPreviewHeight(
            forWidth: width,
            ratio: naturalHeightToWidthRatio
        )
        heightConstraint?.constant = targetHeight
        overflowLabel.isHidden = targetHeight >= naturalHeight - 0.5
    }

    private func notifyPreviewSizeChanged() {
        invalidateIntrinsicContentSize()
        setNeedsLayout()

        var ancestor = superview
        var enclosingToolRow: ToolTimelineRowContentView?
        while let current = ancestor {
            current.setNeedsLayout()
            if enclosingToolRow == nil, let row = current as? ToolTimelineRowContentView {
                enclosingToolRow = row
            }
            ancestor = current.superview
        }

        // Pre-layout the enclosing tool row so its viewport-height constraint
        // sees the new inline image height before the collection view asks the
        // cell for a fresh fitting size.
        enclosingToolRow?.layoutIfNeeded()

        // Image decode often finishes while the user is detached from bottom
        // (scroll-away / recycle). Soft invalidation skips in that state and
        // leaves the row cut off until another interaction; force-invalidate
        // so self-sizing picks up the natural aspect height immediately.
        ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    private func targetPreviewHeight(forWidth width: CGFloat, ratio: CGFloat) -> CGFloat {
        // Expanded read-media rows should grow to the image's natural
        // aspect-fit height until the primary-media timeline safety limit.
        // The outer timeline owns vertical scrolling; fullscreen remains the
        // unrestricted inspection surface for pathological/tall media.
        ImageViewportSizing.fittedHeight(
            forWidth: width,
            heightToWidthRatio: ratio,
            surface: .primaryMedia,
            screenHeight: window?.bounds.height
        )
    }

    private func applyAnimatedRaster(
        data: Data,
        mimeType: String,
        aspectRatio: CGFloat?
    ) {
        imageView.isHidden = false
        animatedImageView?.isHidden = true
        placeholder.stopAnimating()
        placeholder.isHidden = true
        failureLabel.isHidden = true
        accessibilityLabel = "Image preview"
        accessibilityValue = nil
        previewData = data
        previewMimeType = mimeType
        if let aspectRatio, aspectRatio > 0 {
            naturalHeightToWidthRatio = ImageViewportSizing.validatedHeightToWidthRatio(1 / aspectRatio)
        } else {
            naturalHeightToWidthRatio = nil
        }
        animatedRasterPlayback.start(data: data, imageView: imageView, maxPixelSize: maxPixelSize)
        updatePreviewHeightIfNeeded()
        notifyPreviewSizeChanged()
    }

    private func applyDecodedImage(_ image: UIImage?) {
        animatedRasterPlayback.stop()
        imageView.image = image
        imageView.isHidden = false
        animatedImageView?.isHidden = true
        placeholder.stopAnimating()
        placeholder.isHidden = true
        failureLabel.isHidden = image != nil
        accessibilityLabel = image == nil ? "Image unavailable" : "Image preview"
        accessibilityValue = nil

        previewMimeType = nil
        previewData = nil

        guard let image, image.size.width > 0, image.size.height > 0 else {
            naturalHeightToWidthRatio = nil
            heightConstraint?.constant = Self.minPreviewHeight
            notifyPreviewSizeChanged()
            return
        }

        naturalHeightToWidthRatio = ImageViewportSizing.validatedHeightToWidthRatio(
            width: image.size.width,
            height: image.size.height
        )
        updatePreviewHeightIfNeeded()
        notifyPreviewSizeChanged()
    }

    private func applyAnimatedImage(
        dataURLString: String,
        aspectRatio: CGFloat?,
        data: Data,
        mimeType: String
    ) {
        imageView.image = nil
        imageView.isHidden = true
        let animatedImageView = makeAnimatedImageViewIfNeeded()
        animatedImageView.isHidden = false
        animatedImageView.apply(dataURLString: dataURLString)
        placeholder.stopAnimating()
        placeholder.isHidden = true
        failureLabel.isHidden = true
        accessibilityLabel = "Image preview"
        accessibilityValue = nil

        previewData = data
        previewMimeType = mimeType

        if let aspectRatio, aspectRatio > 0 {
            naturalHeightToWidthRatio = ImageViewportSizing.validatedHeightToWidthRatio(1 / aspectRatio)
        } else {
            naturalHeightToWidthRatio = nil
        }
        updatePreviewHeightIfNeeded()
        notifyPreviewSizeChanged()
    }

    @objc private func handleTap() {
        if let data = previewData, let mimeType = previewMimeType, animatedImageView?.isHidden ?? true {
            if ChatReaderOpenLookup.open(.imageData(data, mimeType: mimeType), from: self) {
                return
            }
            FullScreenImageDataPreviewPresenter.present(data: data, mimeType: mimeType, near: self)
            return
        }
        guard let image = imageView.image else { return }
        if ChatReaderOpenLookup.open(.image(image), from: self) {
            return
        }
        FullScreenImageViewController.present(image: image, near: self)
    }

    @objc private func handleAnimatedImageTap() {
        guard let data = previewData,
              let mimeType = previewMimeType else { return }
        if ChatReaderOpenLookup.open(
            .imageData(data, mimeType: mimeType),
            from: self
        ) {
            return
        }
        guard let presenter = nearestViewController else { return }

        FullScreenImageDataPreviewPresenter.present(data: data, mimeType: mimeType, from: presenter)
    }
}

private struct NativeExpandedReadMediaParsed {
    let strippedText: String
    let images: [ImageExtractor.ExtractedImage]
    let audio: [AudioExtractor.ExtractedAudio]
}

private enum NativeExpandedReadMediaParser {
    static func containsImageReadBoilerplate(_ text: String) -> Bool {
        text.components(separatedBy: .newlines).contains { line in
            isImageReadBoilerplate(line)
        }
    }

    static func containsVideoReadBoilerplate(_ text: String) -> Bool {
        text.components(separatedBy: .newlines).contains { line in
            isVideoReadBoilerplate(line)
        }
    }

    static func removingRedundantImageReadBoilerplate(from text: String) -> String {
        text.components(separatedBy: .newlines)
            .filter { line in !isImageReadBoilerplate(line) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func removingRedundantVideoReadBoilerplate(from text: String) -> String {
        text.components(separatedBy: .newlines)
            .filter { line in !isVideoReadBoilerplate(line) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parse(_ output: String) -> NativeExpandedReadMediaParsed {
        let images = ImageExtractor.extract(from: output)
        let audio = AudioExtractor.extract(from: output)

        let strippedText: String
        if images.isEmpty && audio.isEmpty {
            strippedText = visibleReadMediaText(from: output)
        } else {
            var text = output
            let ranges = (images.map(\.range) + audio.map(\.range))
                .sorted { $0.lowerBound > $1.lowerBound }
            for range in ranges {
                text.removeSubrange(range)
            }
            strippedText = visibleReadMediaText(from: text)
        }

        return NativeExpandedReadMediaParsed(
            strippedText: strippedText,
            images: images,
            audio: audio
        )
    }

    private static func visibleReadMediaText(from text: String) -> String {
        text.components(separatedBy: .newlines)
            .filter { !isImageDisplayMetadata($0) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isImageDisplayMetadata(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("[Image:")
    }

    private static func isImageReadBoilerplate(_ line: String) -> Bool {
        isMediaReadBoilerplate(line, prefix: "Read image file ", mimePrefix: "image/")
    }

    private static func isVideoReadBoilerplate(_ line: String) -> Bool {
        isMediaReadBoilerplate(line, prefix: "Read video file ", mimePrefix: "video/")
    }

    /// `Read image file [image/png]`, or since Pi names the file,
    /// `Read image file shots/a b.png [image/png]`: the MIME type is the last
    /// bracket, after the prefix or a space.
    private static func isMediaReadBoilerplate(_ line: String, prefix: String, mimePrefix: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(prefix), trimmed.hasSuffix("]"),
              let open = trimmed.range(of: " [", options: .backwards),
              open.lowerBound >= trimmed.index(trimmed.startIndex, offsetBy: prefix.count - 1) else { return false }

        let mimeType = trimmed[open.upperBound...].dropLast()
        return mimeType.lowercased().hasPrefix(mimePrefix)
    }
}

#if DEBUG
/// Drops the process-wide attachment data cache (`HarnessLaunchReset`).
@MainActor
enum NativeExpandedToolViewCaches {
    static func resetForTesting() { ToolImageAttachmentDataCache.resetForTesting() }
}
#endif
