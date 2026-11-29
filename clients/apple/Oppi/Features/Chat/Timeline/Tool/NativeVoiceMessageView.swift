import UIKit

@MainActor
final class NativeAudioMessageView: UIView {
    private let container = UIView()
    private let stack = UIStackView()
    private let strip = NativeAudioPlayerStripView()
    private let messageLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var id: String?
    private var audioPlayer: AudioPlayerService?
    /// Nil without playable audio: not WAV, no attachment source, or a live stream's empty attachment.
    private var clip: AudioPlayerService.VoiceClipSource?
    private var playbackBehavior: AudioPlaybackBehavior?
    private var durationSeconds: TimeInterval?
    private var isUnavailable = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize {
        let fallbackWidth = (superview?.bounds.width).flatMap { $0 > 0 ? $0 : nil } ?? 375
        let targetWidth = max(1, bounds.width > 0 ? bounds.width : fallbackWidth - 48)
        return CGSize(width: UIView.noIntrinsicMetric, height: fittedSize(forWidth: targetWidth).height)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let targetWidth = max(1, size.width > 0 ? size.width : bounds.width)
        return fittedSize(forWidth: targetWidth)
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let targetWidth = max(1, targetSize.width > 0 ? targetSize.width : bounds.width)
        return fittedSize(forWidth: targetWidth)
    }

    /// UIKit tracks the `loadingItemID` read here and re-runs this when it changes.
    override func updateProperties() {
        super.updateProperties()
        if let id, audioPlayer?.loadingItemID == id {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
    }

    func apply(
        id: String,
        message: String,
        base64: String,
        mimeType: String?,
        playbackBehavior: AudioPlaybackBehavior?,
        audioPlayer: AudioPlayerService?,
        palette: ThemePalette,
        durationSeconds: TimeInterval? = nil
    ) {
        prepareForApply(
            id: id,
            message: message,
            playbackBehavior: playbackBehavior,
            audioPlayer: audioPlayer,
            palette: palette,
            durationSeconds: durationSeconds
        )

        guard MediaMimeType.normalized(mimeType) == "audio/wav" else {
            isUnavailable = true
            refreshStrip()
            return
        }

        clip = .base64(base64)
        isUnavailable = false
        refreshStrip()
    }

    func apply(
        id: String,
        message: String,
        attachmentId: String,
        mimeType: String?,
        playbackBehavior: AudioPlaybackBehavior?,
        audioPlayer: AudioPlayerService?,
        attachmentMediaSourceProvider: ((String, String?, String?) async throws -> AuthenticatedMediaSource)?,
        palette: ThemePalette,
        durationSeconds: TimeInterval? = nil
    ) {
        prepareForApply(
            id: id,
            message: message,
            playbackBehavior: playbackBehavior,
            audioPlayer: audioPlayer,
            palette: palette,
            durationSeconds: durationSeconds
        )

        if attachmentId.isEmpty {
            // Live stream / speaking card: empty attachment is loading/playing, not failure.
            isUnavailable = false
            refreshStrip()
            return
        }

        guard MediaMimeType.normalized(mimeType) == "audio/wav", let attachmentMediaSourceProvider else {
            isUnavailable = true
            refreshStrip()
            return
        }

        clip = .attachment(id: attachmentId, resolve: attachmentMediaSourceProvider)
        isUnavailable = false
        refreshStrip()
    }

    private func prepareForApply(
        id: String,
        message: String,
        playbackBehavior: AudioPlaybackBehavior?,
        audioPlayer: AudioPlayerService?,
        palette: ThemePalette,
        durationSeconds: TimeInterval?
    ) {
        self.id = id
        self.audioPlayer = audioPlayer
        self.playbackBehavior = playbackBehavior
        self.durationSeconds = durationSeconds
        isAccessibilityElement = false
        accessibilityIdentifier = "chat.timeline.row.\(id).audio.message"
        messageLabel.accessibilityIdentifier = "chat.timeline.row.\(id).audio.message.transcript"
        clip = nil
        // A new player instance needs fresh tracking in `updateProperties()`.
        setNeedsUpdateProperties()

        container.backgroundColor = .clear
        container.layer.borderColor = UIColor.clear.cgColor
        messageLabel.textColor = palette.ui.fg
        spinner.color = palette.ui.purple
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byWordWrapping
        paragraphStyle.lineSpacing = 3
        messageLabel.attributedText = trimmedMessage.isEmpty
            ? nil
            : NSAttributedString(
                string: trimmedMessage,
                attributes: [
                    .paragraphStyle: paragraphStyle,
                    .foregroundColor: palette.ui.fg,
                    .font: AppFont.messageBody,
                ]
            )
        messageLabel.isHidden = trimmedMessage.isEmpty
        refreshStrip()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = .clear

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 10

        messageLabel.font = AppFont.messageBody
        messageLabel.numberOfLines = 0
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.hidesWhenStopped = true

        addSubview(container)
        container.addSubview(stack)
        container.addSubview(spinner)
        stack.addArrangedSubview(strip)
        stack.addArrangedSubview(messageLabel)

        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: leadingAnchor),
            container.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.topAnchor.constraint(equalTo: topAnchor),
            container.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            spinner.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
    }

    private func refreshStrip() {
        guard let id else { return }
        strip.apply(
            itemID: id,
            durationSeconds: durationSeconds,
            audioPlayer: audioPlayer,
            isUnavailable: isUnavailable,
            onPlay: { [weak self] in self?.togglePlayback() },
            onExpand: { [weak self] in self?.expand() }
        )
    }

    private func togglePlayback() {
        guard let id, let audioPlayer else { return }
        if audioPlayer.loadingItemID == id {
            audioPlayer.stop()
            refreshStrip()
            return
        }
        if audioPlayer.playingItemID == id
            || audioPlayer.isStreamingPlaybackActive(itemID: id) {
            if audioPlayer.isPaused {
                audioPlayer.resume()
            } else {
                audioPlayer.pause()
            }
            return
        }
        guard let clip else { return }
        audioPlayer.toggleVoiceClip(clip, itemID: id, onUnavailable: markUnavailable(id: id))
    }

    private func expand() {
        guard let id else { return }
        AudioLyricsPlayerPresenter.present(
            from: self,
            title: String(localized: "Voice message"),
            lyrics: messageLabel.attributedText?.string,
            itemID: id,
            audioPlayer: audioPlayer,
            play: { [weak self] _ in
                guard let self else { return }
                let isThisItem = self.audioPlayer?.playingItemID == id
                    || self.audioPlayer?.isStreamingPlaybackActive(itemID: id) == true
                if !isThisItem {
                    self.togglePlayback()
                } else if self.audioPlayer?.isPaused == true {
                    self.audioPlayer?.resume()
                }
            },
            openFile: isUnavailable ? { [weak self] in self?.togglePlayback() } : nil,
            autoplayOnAppear: AudioLyricsPlayerPresenter.shouldAutoplayOnAppear(
                itemID: id,
                audioPlayer: audioPlayer,
                playNow: playbackBehavior == .playNow
            )
        )
    }

    /// The audio could not be decoded or fetched. A reused view ignores its last message's failure.
    private func markUnavailable(id: String) -> @MainActor () -> Void {
        { [weak self] in
            guard let self, self.id == id else { return }
            self.isUnavailable = true
            self.refreshStrip()
        }
    }

    private func fittedSize(forWidth width: CGFloat) -> CGSize {
        let innerWidth = max(1, width)
        let stripHeight = MarkdownInlineAudioLayout.compactHeight
        let messageHeight: CGFloat
        if messageLabel.isHidden {
            messageHeight = 0
        } else {
            messageHeight = ceil(
                messageLabel.sizeThatFits(
                    CGSize(width: innerWidth, height: .greatestFiniteMagnitude)
                ).height
            )
        }
        let spacing: CGFloat = messageLabel.isHidden ? 0 : stack.spacing
        let totalHeight = stripHeight + spacing + messageHeight
        return CGSize(width: width, height: ceil(totalHeight))
    }
}
