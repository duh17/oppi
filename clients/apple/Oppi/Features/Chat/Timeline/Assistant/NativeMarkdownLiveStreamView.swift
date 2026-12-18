import UIKit

/// The box a live stream embed takes in a document: the stream's own aspect once known (from
/// an earlier view of it in this run), 16:9 before. A tall stream (a phone in portrait) stops
/// at 1¼ times the width and letterboxes, so it never becomes a column the page scrolls past.
/// `![label|300]` or `![label|300x200]` sizes the box as it sizes an image.
@MainActor
enum LiveStreamEmbedLayout {
    static let fallbackAspect: CGFloat = 16.0 / 9.0
    private static let fallbackWidth: CGFloat = 320
    /// Pictures seen this run, by server and stream: a later render sizes from the start.
    private static var knownPictures: [String: CGSize] = [:]

    static func width(forWidth width: CGFloat, size: MarkdownEmbedSize?) -> CGFloat {
        let available = width.isFinite && width > 0 ? width : fallbackWidth
        return size.map { min(available, CGFloat($0.width)) } ?? available
    }

    static func height(forWidth width: CGFloat, size: MarkdownEmbedSize?, picture: CGSize?) -> CGFloat {
        if let height = size?.height { return CGFloat(height) }
        let boxWidth = self.width(forWidth: width, size: size)
        let aspect = picture.flatMap { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : nil } ?? fallbackAspect
        return ceil(min(boxWidth / aspect, boxWidth * 1.25))
    }

    static func knownPicture(serverID: String?, name: String) -> CGSize? {
        knownPictures["\(serverID ?? "")/\(name)"]
    }

    static func remember(_ picture: CGSize, serverID: String?, name: String) {
        knownPictures["\(serverID ?? "")/\(name)"] = picture
    }
}

/// A live stream in a Markdown document, `![Simulator](stream:sim)`: a compact live view of the
/// document's server's stream. It connects only while it shows on screen in its own window's
/// active, unlocked scene; scrolled away by any scroll view it is in or under one's bars or
/// composer, clipped away, inside a hidden view, backgrounded or removed, its socket closes. "Not live" while nothing publishes; when a
/// publish it showed ends, its last picture stays, marked Paused, until the next one. It starts
/// muted; while the publish carries audio a speaker in its corner turns the sound on and off,
/// and with the sound on, the app going to the background keeps the stream playing, audio only.
/// A tap opens the stream's viewer, beside the chat where there is room. Its hold menu's Picture
/// in Picture hands the stream to the floating window (`LiveStreamPictureInPicture`), which keeps it playing
/// when the embed scrolls away or is reused for another stream; it has no menu where the device
/// has no Picture in Picture.
///
/// An image or PDF export draws a still card with the stream's name and never connects: an
/// export renders in `.export` mode, which never asks for a player.
@MainActor
final class NativeMarkdownLiveStreamView: UIView {
    private let box = UIView()
    /// Replaced when Picture in Picture keeps the current one past a change of embed.
    private var picture = LiveStreamPictureView()
    private let overlay = LiveStreamStatusOverlay(compact: true)
    private let soundButton = SoundButton()
    private let card = UILabel()
    private var heightConstraint: NSLayoutConstraint?
    /// The box's width for a sized embed; without a size it spans the column.
    private var sizedWidth: NSLayoutConstraint?
    private var fullWidth: NSLayoutConstraint?
    private var embed: MarkdownStreamEmbed?
    private var renderingMode: ContentRenderingMode = .live
    private var displayWidth: CGFloat = 320
    private var player: LiveStreamPlayer?
    /// What the accessibility actions offer now (export, sound, muted), so a scroll that changes
    /// none of it does not make them again.
    private var actionsShown: (still: Bool, sound: Bool, muted: Bool)?
    /// Every scroll view it is in: any of them scrolling can move it on or off screen.
    private var scrollObservations: [NSKeyValueObservation] = []
    /// The host shows this view only while an agent's turn runs (a tool row's live view): a
    /// paused picture waits for the agent (`LiveStreamStatus`).
    var waitsForAgent = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = [.image, .button]
        accessibilityIdentifier = "markdown.liveStream"
        box.layer.cornerRadius = 10
        box.layer.cornerCurve = .continuous
        box.clipsToBounds = true
        box.backgroundColor = .black
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        card.font = .scaled(.subheadline, .semibold)
        card.textColor = UIColor.white.withAlphaComponent(0.8)
        card.textAlignment = .center
        card.numberOfLines = 2
        for subview in [picture, overlay, card] as [UIView] {
            fill(box, with: subview)
        }
        soundButton.accessibilityIdentifier = "markdown.liveStream.sound"
        soundButton.isHidden = true
        soundButton.addAction(UIAction { [weak self] _ in self?.toggleSound() }, for: .primaryActionTriggered)
        soundButton.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(soundButton)
        let height = heightAnchor.constraint(equalToConstant: LiveStreamEmbedLayout.height(forWidth: 320, size: nil, picture: nil))
        height.priority = .required - 1
        let sized = box.widthAnchor.constraint(equalToConstant: 320)
        sized.priority = .required - 1
        let full = box.trailingAnchor.constraint(equalTo: trailingAnchor)
        NSLayoutConstraint.activate([
            height, full,
            soundButton.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            soundButton.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            box.topAnchor.constraint(equalTo: topAnchor),
            box.bottomAnchor.constraint(equalTo: bottomAnchor),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
        heightConstraint = height
        sizedWidth = sized
        fullWidth = full
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(openViewer)))
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    private func fill(_ box: UIView, with subview: UIView, below sibling: UIView? = nil) {
        subview.translatesAutoresizingMaskIntoConstraints = false
        if let sibling { box.insertSubview(subview, belowSubview: sibling) } else { box.addSubview(subview) }
        NSLayoutConstraint.activate([
            subview.topAnchor.constraint(equalTo: box.topAnchor),
            subview.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            subview.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            subview.trailingAnchor.constraint(equalTo: box.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(embed: MarkdownStreamEmbed, renderingMode: ContentRenderingMode, preferredDisplayWidth: CGFloat?) {
        let width = preferredDisplayWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? (bounds.width > 0 ? bounds.width : 320)
        displayWidth = width
        if embed != self.embed || renderingMode != self.renderingMode {
            player?.setActive(false)
            if player?.isInPictureInPicture == true {
                // Picture in Picture keeps the player and its picture: the next stream draws
                // in a new one.
                picture.removeFromSuperview()
                picture = LiveStreamPictureView()
                fill(box, with: picture, below: overlay)
                box.bringSubviewToFront(soundButton)
            }
            player = nil
            self.embed = embed
            self.renderingMode = renderingMode
        }
        accessibilityLabel = String(localized: "Live stream \(embed.displayLabel)")
        let still = renderingMode == .export
        picture.isHidden = still
        overlay.isHidden = still
        soundButton.isHidden = still || player?.hasAudio != true
        card.isHidden = !still
        applyActions()
        card.text = "\(embed.displayLabel)\n" + String(localized: "Live stream")
        box.backgroundColor = still ? UIColor(white: 0.12, alpha: 1) : .black
        sizedWidth?.isActive = embed.size != nil
        fullWidth?.isActive = embed.size == nil
        setBox(picture: LiveStreamEmbedLayout.knownPicture(serverID: embed.serverID, name: embed.name))
        setNeedsUpdateProperties()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scrollObservations = []
        guard window != nil else {
            // Off the window no update pass runs: stop here.
            player?.setActive(false)
            return
        }
        var view = superview
        while let current = view {
            if let scrollView = current as? UIScrollView {
                scrollObservations.append(scrollView.observe(\.contentOffset, options: []) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.setNeedsUpdateProperties() }
                })
            }
            view = current.superview
        }
        setNeedsUpdateProperties()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 0, abs(bounds.width - displayWidth) > 0.5 {
            displayWidth = bounds.width
            setBox(picture: player?.pictureSize ?? embed.flatMap {
                LiveStreamEmbedLayout.knownPicture(serverID: $0.serverID, name: $0.name)
            })
        }
        setNeedsUpdateProperties()
    }

    /// Reads the player, its window's scene phase and App Lock; scrolling and window moves ask
    /// again.
    override func updateProperties() {
        super.updateProperties()
        guard let embed, renderingMode != .export else { return }
        let onScreen = isShowingOnScreen
        let sceneShows = AppScenePhase.shared.phase(of: window?.windowScene) == .active && !AppLockService.shared.isLocked
        let showing = onScreen && sceneShows
        if showing, player == nil, let root = AppRootEnvironment.near(self),
           let serverID = embed.serverID ?? root.opener.windowServerId {
            let player = root.liveStreamPlayer(serverId: serverID, name: embed.name, surface: "inline", startsMuted: true)
            player.attach(picture)
            self.player = player
        }
        applyActions()
        guard let player else {
            soundButton.isHidden = true
            return
        }
        player.setActive(showing, inBackground: onScreen && !sceneShows)
        soundButton.isHidden = !player.hasAudio
        soundButton.setMuted(player.isMuted)
        overlay.apply(
            LiveStreamStatus(
                player.phase, name: embed.name, inPictureInPicture: player.isInPictureInPicture, waitsForAgent: waitsForAgent
            ),
            showsDetail: box.bounds.height >= 140
        )
        accessibilityValue = LiveStreamStatus.kind(player.phase)
        if let size = player.pictureSize {
            LiveStreamEmbedLayout.remember(size, serverID: embed.serverID, name: embed.name)
            setBox(picture: size)
        }
    }

    /// Some of it shows: in a window, nothing it is in hidden or transparent, and inside the
    /// window and the visible part of every scroll view and every clipping view it is in. A
    /// scroll view's content inset is what lies under its bars or composer, so that part does
    /// not show.
    var isShowingOnScreen: Bool {
        guard let window, bounds.width > 0, bounds.height > 0 else { return false }
        var visible = convert(bounds, to: window).intersection(window.bounds)
        var view: UIView? = self
        while let current = view, !visible.isEmpty {
            if current.isHidden || current.alpha <= 0.01 { return false }
            if let scrollView = current as? UIScrollView {
                let shown = scrollView.bounds.inset(by: scrollView.adjustedContentInset)
                guard shown.width > 0, shown.height > 0 else { return false }
                visible = visible.intersection(scrollView.convert(shown, to: window))
            } else if current.clipsToBounds {
                visible = visible.intersection(current.convert(current.bounds, to: window))
            }
            view = current.superview
        }
        return !visible.isEmpty
    }

    /// Sizes the box for `picture` (nil: 16:9). A change after it was laid out asks the
    /// enclosing timeline or reader to measure the row again.
    private func setBox(picture: CGSize?) {
        let size = embed?.size
        sizedWidth?.constant = LiveStreamEmbedLayout.width(forWidth: displayWidth, size: size)
        let height = LiveStreamEmbedLayout.height(forWidth: displayWidth, size: size, picture: picture)
        guard let heightConstraint, abs(heightConstraint.constant - height) > 0.5 else { return }
        heightConstraint.constant = height
        invalidateIntrinsicContentSize()
        if window != nil {
            ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self, deferToNextRunLoop: true)
        }
    }

    /// The hold menu's Picture in Picture, and the speaker's Mute or Unmute while the stream has
    /// sound, for VoiceOver and automation.
    private func applyActions() {
        let shown = (still: renderingMode == .export, sound: player?.hasAudio == true, muted: player?.isMuted != false)
        if let actionsShown, actionsShown == shown { return }
        actionsShown = shown
        guard !shown.still else {
            accessibilityCustomActions = nil
            return
        }
        var actions: [UIAccessibilityCustomAction] = []
        if shown.sound {
            let title = shown.muted ? String(localized: "Unmute") : String(localized: "Mute")
            actions.append(UIAccessibilityCustomAction(name: title) { [weak self] _ in
                self?.toggleSound()
                return true
            })
        }
        if LiveStreamPictureInPicture.isSupported {
            actions.append(UIAccessibilityCustomAction(name: String(localized: "Picture in Picture")) { [weak self] _ in
                self?.togglePictureInPicture()
                return true
            })
        }
        accessibilityCustomActions = actions.isEmpty ? nil : actions
    }

    /// The speaker: mutes or unmutes this embed's stream.
    func toggleSound() {
        guard let player else { return }
        player.setMuted(!player.isMuted)
    }

    /// Opens the stream's viewer: a tap, accessibility activation, and a host's Open button.
    @objc func openViewer() {
        guard let embed, renderingMode != .export, let root = AppRootEnvironment.near(self) else { return }
        root.opener.follow(.pane(PaneLink(server: nil, route: .stream(embed.name)), sourceServerID: embed.serverID))
    }

    override func accessibilityActivate() -> Bool {
        openViewer()
        return true
    }

    /// Starts Picture in Picture for this embed's stream, or closes it while it shows it.
    func togglePictureInPicture() {
        guard let embed, renderingMode != .export, let root = AppRootEnvironment.near(self) else { return }
        let pictureInPicture = LiveStreamPictureInPicture.shared
        if let player, player.isInPictureInPicture {
            pictureInPicture.stop()
            return
        }
        let player: LiveStreamPlayer
        if let current = self.player {
            player = current
        } else {
            guard let serverID = embed.serverID ?? root.opener.windowServerId else { return }
            player = root.liveStreamPlayer(serverId: serverID, name: embed.name, surface: "inline", startsMuted: true)
            player.attach(picture)
            self.player = player
        }
        let opener = root.opener
        let link = PaneLink(server: nil, route: .stream(embed.name))
        pictureInPicture.start(
            player: player,
            picture: picture,
            sourceShows: { [weak self, weak player] in
                guard let self, let player, self.player === player else { return false }
                return self.isShowingOnScreen
            },
            reopen: { opener.follow(.pane(link, sourceServerID: embed.serverID)) }
        )
        setNeedsUpdateProperties()
    }
}

extension NativeMarkdownLiveStreamView: UIContextMenuInteractionDelegate {
    /// Picture in Picture, where the device has it; no menu on an export or without it.
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard embed != nil, renderingMode != .export, LiveStreamPictureInPicture.isSupported else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            return UIMenu(children: [self.pictureInPictureAction()])
        }
    }

    func pictureInPictureAction() -> UIAction {
        let showing = player?.isInPictureInPicture == true
        let action = UIAction(
            title: showing ? String(localized: "Close Picture in Picture") : String(localized: "Picture in Picture"),
            image: UIImage(systemName: showing ? "pip.exit" : "pip.enter")
        ) { [weak self] _ in self?.togglePictureInPicture() }
        action.accessibilityIdentifier = "markdown.liveStream.pictureInPicture"
        return action
    }
}

/// The embed's speaker: a small dark circle over the picture's corner, a speaker or a struck-out
/// one, that takes touches a little past its edge so it is easy to hit.
private final class SoundButton: UIButton {
    private static let side: CGFloat = 30
    private static let touchMargin: CGFloat = 7

    override init(frame: CGRect) {
        super.init(frame: frame)
        var configuration = UIButton.Configuration.filled()
        configuration.baseBackgroundColor = UIColor.black.withAlphaComponent(0.6)
        configuration.baseForegroundColor = .white
        configuration.cornerStyle = .capsule
        configuration.contentInsets = .zero
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        self.configuration = configuration
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.side),
            heightAnchor.constraint(equalToConstant: Self.side),
        ])
        setMuted(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var muted: Bool?

    func setMuted(_ muted: Bool) {
        guard muted != self.muted else { return }
        self.muted = muted
        configuration?.image = UIImage(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        accessibilityLabel = muted ? String(localized: "Unmute") : String(localized: "Mute")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -Self.touchMargin, dy: -Self.touchMargin).contains(point)
    }
}
