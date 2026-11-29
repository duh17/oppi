import UIKit

/// Compact play/progress/expand strip of a voice message. A file embed has its
/// own card with a cover (`NativeAudioTrackCardView`).
@MainActor
final class NativeAudioPlayerStripView: UIView, InlineAudioPlaybackView {
    private let playButton = UIButton(type: .system)
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private let timeLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let expandButton = UIButton(type: .system)
    private let unavailableLabel = UILabel()

    private(set) var playbackItemID: String?
    private var itemID: String? { playbackItemID }
    private var audioPlayer: AudioPlayerService?
    private var durationSeconds: TimeInterval?
    private var onPlay: (() -> Void)?
    private var onExpand: (() -> Void)?
    private var isUnavailable = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// UIKit tracks the `AudioPlayerService` reads made while repainting
    /// (item IDs, pause state, elapsed time, duration) and re-runs this on change.
    override func updateProperties() {
        super.updateProperties()
        refreshPlaybackChrome()
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: MarkdownInlineAudioLayout.compactHeight)
    }

    func apply(
        itemID: String,
        durationSeconds: TimeInterval?,
        audioPlayer: AudioPlayerService?,
        isUnavailable: Bool,
        onPlay: @escaping () -> Void,
        onExpand: @escaping () -> Void
    ) {
        playbackItemID = itemID
        self.audioPlayer = audioPlayer
        self.durationSeconds = durationSeconds
        self.isUnavailable = isUnavailable
        self.onPlay = onPlay
        self.onExpand = onExpand
        accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.strip"
        playButton.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.play"
        expandButton.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.expand"
        timeLabel.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.time"

        let palette = ThemeRuntimeState.currentPalette()
        backgroundColor = palette.ui.bgDark
        layer.borderColor = palette.ui.comment.withAlphaComponent(0.25).cgColor
        playButton.tintColor = palette.ui.fg
        loadingIndicator.color = palette.ui.comment
        expandButton.tintColor = palette.ui.fg
        timeLabel.textColor = palette.ui.comment
        progressView.progressTintColor = palette.ui.fg
        progressView.trackTintColor = palette.ui.comment.withAlphaComponent(0.25)
        unavailableLabel.textColor = palette.ui.comment

        unavailableLabel.isHidden = !isUnavailable
        playButton.isHidden = isUnavailable
        timeLabel.isHidden = isUnavailable
        expandButton.isHidden = false
        isAccessibilityElement = false
        playButton.isAccessibilityElement = !playButton.isHidden
        expandButton.isAccessibilityElement = true
        expandButton.accessibilityLabel = isUnavailable ? "Open audio file" : "Expand player"
        refreshPlaybackChrome()
        // A new player instance needs fresh tracking in `updateProperties()`.
        setNeedsUpdateProperties()
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        layer.cornerRadius = 12
        layer.borderWidth = 1

        playButton.translatesAutoresizingMaskIntoConstraints = false
        playButton.addTarget(self, action: #selector(handlePlay), for: .touchUpInside)
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.hidesWhenStopped = true
        loadingIndicator.isUserInteractionEnabled = false
        playButton.addSubview(loadingIndicator)

        timeLabel.font = .preferredFont(forTextStyle: .caption1)
        timeLabel.adjustsFontForContentSizeCategory = true

        progressView.translatesAutoresizingMaskIntoConstraints = false
        progressView.progress = 0

        expandButton.translatesAutoresizingMaskIntoConstraints = false
        expandButton.setImage(
            UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)),
            for: .normal
        )
        expandButton.addTarget(self, action: #selector(handleExpand), for: .touchUpInside)
        expandButton.accessibilityLabel = "Expand player"

        // Without this, the label's zero autoresizing frame pins the centered
        // controls to y=0 and Auto Layout can break the 64pt height instead.
        unavailableLabel.translatesAutoresizingMaskIntoConstraints = false
        unavailableLabel.font = .preferredFont(forTextStyle: .subheadline)
        unavailableLabel.adjustsFontForContentSizeCategory = true
        unavailableLabel.text = String(localized: "Audio unavailable")
        unavailableLabel.isHidden = true

        // The clock sits at the leading edge of the space between the controls.
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let textRow = UIStackView(arrangedSubviews: [timeLabel, spacer])
        textRow.axis = .horizontal
        textRow.alignment = .center
        textRow.spacing = 8
        textRow.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textRow.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let playHit = UIView()
        playHit.translatesAutoresizingMaskIntoConstraints = false
        playHit.addSubview(playButton)
        let expandHit = UIView()
        expandHit.translatesAutoresizingMaskIntoConstraints = false
        expandHit.addSubview(expandButton)

        let controls = UIStackView(arrangedSubviews: [playHit, textRow, expandHit])
        controls.axis = .horizontal
        controls.alignment = .center
        controls.spacing = 8
        controls.translatesAutoresizingMaskIntoConstraints = false

        addSubview(controls)
        addSubview(progressView)
        addSubview(unavailableLabel)

        NSLayoutConstraint.activate([
            playHit.widthAnchor.constraint(equalToConstant: 44),
            playHit.heightAnchor.constraint(equalToConstant: 44),
            expandHit.widthAnchor.constraint(equalToConstant: 44),
            expandHit.heightAnchor.constraint(equalToConstant: 44),
            playButton.leadingAnchor.constraint(equalTo: playHit.leadingAnchor),
            playButton.trailingAnchor.constraint(equalTo: playHit.trailingAnchor),
            playButton.topAnchor.constraint(equalTo: playHit.topAnchor),
            playButton.bottomAnchor.constraint(equalTo: playHit.bottomAnchor),
            loadingIndicator.centerXAnchor.constraint(equalTo: playButton.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            expandButton.leadingAnchor.constraint(equalTo: expandHit.leadingAnchor),
            expandButton.trailingAnchor.constraint(equalTo: expandHit.trailingAnchor),
            expandButton.topAnchor.constraint(equalTo: expandHit.topAnchor),
            expandButton.bottomAnchor.constraint(equalTo: expandHit.bottomAnchor),
            progressView.heightAnchor.constraint(equalToConstant: 3),
            controls.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            controls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            // Centered: the progress line below is hidden while idle.
            controls.centerYAnchor.constraint(equalTo: centerYAnchor),
            progressView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            progressView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            progressView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            unavailableLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            unavailableLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -54),
            unavailableLabel.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            heightAnchor.constraint(equalToConstant: MarkdownInlineAudioLayout.compactHeight),
        ])
    }

    private func refreshPlaybackChrome() {
        let state = InlineAudioPlaybackState(itemID: itemID, player: audioPlayer)
        if state.isLoading {
            loadingIndicator.startAnimating()
            playButton.setImage(
                UIImage(
                    systemName: "xmark",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 8, weight: .bold)
                ),
                for: .normal
            )
        } else {
            loadingIndicator.stopAnimating()
            let imageName = state.isPlaying ? "pause.fill" : "play.fill"
            playButton.setImage(
                UIImage(
                    systemName: imageName,
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
                ),
                for: .normal
            )
        }
        playButton.accessibilityLabel = state.accessibilityLabel

        // Idle: the clip's length alone, or nothing until it is known. The
        // elapsed clock and progress line appear only for this clip's playback.
        guard state.isActive else {
            timeLabel.text = durationSeconds.map { AudioPlaybackTimeFormatting.clock($0) }
            progressView.isHidden = true
            progressView.progress = 0
            return
        }
        let elapsed = audioPlayer?.currentTime ?? 0
        let duration = audioPlayer?.duration ?? durationSeconds
        timeLabel.text = AudioPlaybackTimeFormatting.elapsedDuration(elapsed: elapsed, duration: duration)
        progressView.isHidden = isUnavailable
        if let duration, duration > 0 {
            progressView.progress = Float(min(max(elapsed / duration, 0), 1))
        } else {
            progressView.progress = 0
        }
    }

    @objc private func handlePlay() {
        onPlay?()
        refreshPlaybackChrome()
    }

    @objc private func handleExpand() {
        onExpand?()
    }
}
