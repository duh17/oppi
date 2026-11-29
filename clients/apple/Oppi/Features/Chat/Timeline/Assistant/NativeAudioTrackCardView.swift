import UIKit

/// The inline card for an audio file embed: its cover with the play control
/// on it, the title over artist and album, and a waveform scrubber with the
/// clock. A quiet tint from the cover's dominant colour sits behind it.
///
/// Identifiers match the voice strip's (`chat.timeline.row.<item>.audio.*`),
/// so tests and the now-playing pill find either the same way.
@MainActor
final class NativeAudioTrackCardView: UIView, InlineAudioPlaybackView {
    struct Content {
        var itemID: String
        var label: AudioTrackLabel
        /// Nil while the file's headers are being read.
        var artwork: AudioArtworkRequest?
        var durationSeconds: TimeInterval?
        var levels: [Float]?
        var audioPlayer: AudioPlayerService?
        var isUnavailable: Bool
        /// What shows in place of the controls while unavailable: a data source's refusal in its
        /// own words. Nil says "Audio unavailable".
        var unavailableReason: String?
        /// The card's own read runs before playback can start (a data source's track): it shows
        /// as loading, and a tap waits for it.
        var isPreparing = false
        var onPlay: () -> Void
        var onExpand: () -> Void
        var onSeek: (TimeInterval) -> Void
    }

    nonisolated static let height: CGFloat = 96
    private static let artworkSide: CGFloat = 72

    private let tintLayer = CAGradientLayer()
    private let artworkView = AudioArtworkView(cornerRadius: 10)
    private let playButton = UIButton(type: .custom)
    private let playGlyph = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let playSymbol = UIImageView()
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let scrubber = AudioWaveformScrubber()
    private let timeLabel = UILabel()
    private let unavailableLabel = UILabel()
    private let expandButton = UIButton(type: .system)

    private(set) var playbackItemID: String?
    private var content: Content?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.height)
    }

    /// UIKit tracks the `AudioPlayerService` reads made while repainting and
    /// re-runs this on change.
    override func updateProperties() {
        super.updateProperties()
        refreshPlaybackChrome()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = bounds
        CATransaction.commit()
    }

    func apply(_ content: Content) {
        self.content = content
        let itemID = content.itemID
        playbackItemID = itemID
        accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.strip"
        playButton.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.play"
        expandButton.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.expand"
        timeLabel.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.time"
        titleLabel.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.title"
        subtitleLabel.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.subtitle"
        scrubber.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.scrubber"
        artworkView.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.artwork"

        let palette = ThemeRuntimeState.currentPalette().ui
        backgroundColor = palette.bgDark
        layer.borderColor = palette.comment.withAlphaComponent(0.22).cgColor
        titleLabel.textColor = palette.fg
        subtitleLabel.textColor = palette.comment
        timeLabel.textColor = palette.comment
        unavailableLabel.textColor = palette.comment
        expandButton.tintColor = palette.fg
        loadingIndicator.color = .white
        scrubber.playedColor = palette.fg
        scrubber.remainingColor = palette.comment.withAlphaComponent(0.4)

        titleLabel.text = content.label.title
        // Generated clips share prefixes (`take-4bit-overlap`, `take-4bit-stream`):
        // a file name keeps its distinguishing end visible. A tag title reads from the start.
        titleLabel.lineBreakMode = content.label.titleIsFileName ? .byTruncatingMiddle : .byTruncatingTail
        subtitleLabel.text = content.label.subtitle
        subtitleLabel.isHidden = content.label.subtitle == nil
        scrubber.levels = content.levels
        scrubber.duration = content.durationSeconds

        let unavailable = content.isUnavailable
        artworkView.apply(content.artwork, unavailable: unavailable)
        if content.artwork == nil || unavailable { applyTint(nil) }
        playButton.isHidden = unavailable
        unavailableLabel.accessibilityIdentifier = "chat.timeline.row.\(itemID).audio.unavailable"
        expandButton.accessibilityLabel = unavailable
            ? String(localized: "Open audio file")
            : String(localized: "Expand player")
        refreshPlaybackChrome()
        // A new player instance needs fresh tracking in `updateProperties()`.
        setNeedsUpdateProperties()
    }

    // MARK: Layout

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        clipsToBounds = true
        // The cover's colour, strongest behind the cover and gone by the trailing edge.
        tintLayer.startPoint = CGPoint(x: 0, y: 0.5)
        tintLayer.endPoint = CGPoint(x: 1, y: 0.5)
        layer.addSublayer(tintLayer)
        artworkView.onArtwork = { [weak self] artwork in self?.applyTint(artwork.tint) }

        playButton.addAction(UIAction { [weak self] _ in
            self?.content?.onPlay()
            self?.refreshPlaybackChrome()
        }, for: .primaryActionTriggered)
        // The whole cover is the play target; the glyph is a small disc on it.
        playGlyph.isUserInteractionEnabled = false
        playGlyph.layer.cornerRadius = 17
        playGlyph.clipsToBounds = true
        playSymbol.tintColor = .white
        playSymbol.contentMode = .center
        loadingIndicator.hidesWhenStopped = true
        loadingIndicator.isUserInteractionEnabled = false

        titleLabel.font = UIFont.scaled(.subheadline, .semibold)
        subtitleLabel.font = UIFont.scaled(.footnote)
        timeLabel.font = UIFont.scaled(.caption1, monospacedDigits: true)
        unavailableLabel.font = UIFont.scaled(.footnote)
        for label in [titleLabel, subtitleLabel, timeLabel, unavailableLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 1
        }
        // A source's refusal is a sentence: it may take the scrubber's two lines.
        unavailableLabel.numberOfLines = 2
        subtitleLabel.lineBreakMode = .byTruncatingTail
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        scrubber.setContentHuggingPriority(.defaultLow, for: .horizontal)

        expandButton.setImage(
            UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)),
            for: .normal
        )
        expandButton.addAction(UIAction { [weak self] _ in self?.content?.onExpand() }, for: .primaryActionTriggered)

        let names = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        names.axis = .vertical
        names.spacing = 1
        let seekRow = UIStackView(arrangedSubviews: [scrubber, timeLabel, unavailableLabel])
        seekRow.axis = .horizontal
        seekRow.alignment = .center
        seekRow.spacing = 8
        let column = UIStackView(arrangedSubviews: [names, seekRow])
        column.axis = .vertical
        column.distribution = .equalSpacing

        for view in [artworkView, playButton, column, expandButton] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [playGlyph, loadingIndicator] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            playButton.addSubview(view)
        }
        playSymbol.translatesAutoresizingMaskIntoConstraints = false
        playGlyph.contentView.addSubview(playSymbol)

        let side = Self.artworkSide
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            artworkView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            artworkView.centerYAnchor.constraint(equalTo: centerYAnchor),
            artworkView.widthAnchor.constraint(equalToConstant: side),
            artworkView.heightAnchor.constraint(equalToConstant: side),
            playButton.leadingAnchor.constraint(equalTo: artworkView.leadingAnchor),
            playButton.trailingAnchor.constraint(equalTo: artworkView.trailingAnchor),
            playButton.topAnchor.constraint(equalTo: artworkView.topAnchor),
            playButton.bottomAnchor.constraint(equalTo: artworkView.bottomAnchor),
            playGlyph.centerXAnchor.constraint(equalTo: playButton.centerXAnchor),
            playGlyph.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            playGlyph.widthAnchor.constraint(equalToConstant: 34),
            playGlyph.heightAnchor.constraint(equalToConstant: 34),
            playSymbol.centerXAnchor.constraint(equalTo: playGlyph.contentView.centerXAnchor),
            playSymbol.centerYAnchor.constraint(equalTo: playGlyph.contentView.centerYAnchor),
            loadingIndicator.centerXAnchor.constraint(equalTo: playButton.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            column.leadingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 12),
            column.trailingAnchor.constraint(equalTo: expandButton.leadingAnchor, constant: -2),
            column.topAnchor.constraint(equalTo: artworkView.topAnchor, constant: 2),
            column.bottomAnchor.constraint(equalTo: artworkView.bottomAnchor),
            scrubber.heightAnchor.constraint(equalToConstant: 28),
            expandButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            expandButton.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            expandButton.widthAnchor.constraint(equalToConstant: 44),
            expandButton.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    private func applyTint(_ tint: UIColor?) {
        guard let tint else {
            tintLayer.colors = nil
            return
        }
        tintLayer.colors = [tint.withAlphaComponent(0.22).cgColor, tint.withAlphaComponent(0).cgColor]
    }

    // MARK: Playback

    private func refreshPlaybackChrome() {
        guard let content else { return }
        let state = InlineAudioPlaybackState(itemID: content.itemID, player: content.audioPlayer)
        // In place of the scrubber: why there is nothing to play, or why this item's playback
        // failed ("The track changed while it played"); play stays, so a tap tries again.
        let failure = content.audioPlayer?.playbackFailure.flatMap { $0.itemID == content.itemID ? $0.reason : nil }
        let words = content.isUnavailable
            ? content.unavailableReason ?? String(localized: "Audio unavailable")
            : failure
        scrubber.isHidden = words != nil
        timeLabel.isHidden = words != nil
        unavailableLabel.isHidden = words == nil
        unavailableLabel.text = words
        if content.isPreparing {
            loadingIndicator.startAnimating()
            playSymbol.image = nil
        } else if state.isLoading {
            loadingIndicator.startAnimating()
            playSymbol.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
        } else {
            loadingIndicator.stopAnimating()
            playSymbol.image = UIImage(
                systemName: state.isPlaying ? "pause.fill" : "play.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            )
        }
        playButton.accessibilityLabel = content.isPreparing ? String(localized: "Loading audio") : state.accessibilityLabel

        // Idle: the clip's length alone. The elapsed clock, played bars and
        // seeking belong only to this clip's playback.
        guard state.isActive else {
            timeLabel.text = content.durationSeconds.map { AudioPlaybackTimeFormatting.clock($0) }
            scrubber.progress = nil
            scrubber.onSeek = nil
            return
        }
        let elapsed = content.audioPlayer?.currentTime ?? 0
        let duration = content.audioPlayer?.duration ?? content.durationSeconds
        timeLabel.text = AudioPlaybackTimeFormatting.elapsedDuration(elapsed: elapsed, duration: duration)
        scrubber.duration = duration
        if let duration, duration > 0 {
            scrubber.progress = min(max(elapsed / duration, 0), 1)
            let seek = content.onSeek
            scrubber.onSeek = { fraction in seek(fraction * duration) }
        } else {
            scrubber.progress = 0
            scrubber.onSeek = nil
        }
    }
}

/// An inline view that plays one item, so the now-playing pill can tell when
/// that item's own controls are on screen.
@MainActor
protocol InlineAudioPlaybackView: UIView {
    var playbackItemID: String? { get }
}

/// One inline item's view of the shared player: whether it is this item that
/// plays, pauses or loads, and what its play control says.
@MainActor
struct InlineAudioPlaybackState {
    let isActive: Bool
    let isLoading: Bool
    let isPlaying: Bool

    init(itemID: String?, player: AudioPlayerService?) {
        guard let itemID, let player else {
            isActive = false
            isLoading = false
            isPlaying = false
            return
        }
        isActive = player.playingItemID == itemID || player.isStreamingPlaybackActive(itemID: itemID)
        isLoading = player.loadingItemID == itemID
        isPlaying = isActive && !player.isPaused
    }

    var accessibilityLabel: String {
        if isLoading { return String(localized: "Cancel Loading") }
        return isPlaying ? String(localized: "Pause audio") : String(localized: "Play audio")
    }
}
