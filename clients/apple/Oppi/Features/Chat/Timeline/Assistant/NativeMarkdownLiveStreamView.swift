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
/// document's server's stream. It connects only while it shows on screen in an active, unlocked
/// scene; scrolled away or under its scroll view's bars or composer, inside a hidden view,
/// backgrounded or removed, its socket closes. "Not live" while nothing publishes. A tap opens
/// the stream's viewer, beside the chat where there is room.
///
/// An image or PDF export draws a still card with the stream's name and never connects: an
/// export renders in `.export` mode, which never asks for a player.
@MainActor
final class NativeMarkdownLiveStreamView: UIView {
    private let box = UIView()
    private let picture = LiveStreamPictureView()
    private let overlay = LiveStreamStatusOverlay(compact: true)
    private let card = UILabel()
    private var heightConstraint: NSLayoutConstraint?
    /// The box's width for a sized embed; without a size it spans the column.
    private var sizedWidth: NSLayoutConstraint?
    private var fullWidth: NSLayoutConstraint?
    private var embed: MarkdownStreamEmbed?
    private var renderingMode: ContentRenderingMode = .live
    private var displayWidth: CGFloat = 320
    private var player: LiveStreamPlayer?
    private var scrollObservation: NSKeyValueObservation?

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
            subview.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(subview)
            NSLayoutConstraint.activate([
                subview.topAnchor.constraint(equalTo: box.topAnchor),
                subview.bottomAnchor.constraint(equalTo: box.bottomAnchor),
                subview.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                subview.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            ])
        }
        let height = heightAnchor.constraint(equalToConstant: LiveStreamEmbedLayout.height(forWidth: 320, size: nil, picture: nil))
        height.priority = .required - 1
        let sized = box.widthAnchor.constraint(equalToConstant: 320)
        sized.priority = .required - 1
        let full = box.trailingAnchor.constraint(equalTo: trailingAnchor)
        NSLayoutConstraint.activate([
            height, full,
            box.topAnchor.constraint(equalTo: topAnchor),
            box.bottomAnchor.constraint(equalTo: bottomAnchor),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
        heightConstraint = height
        sizedWidth = sized
        fullWidth = full
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(openViewer)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(embed: MarkdownStreamEmbed, renderingMode: ContentRenderingMode, preferredDisplayWidth: CGFloat?) {
        let width = preferredDisplayWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? (bounds.width > 0 ? bounds.width : 320)
        displayWidth = width
        if embed != self.embed || renderingMode != self.renderingMode {
            player?.setActive(false)
            player = nil
            self.embed = embed
            self.renderingMode = renderingMode
        }
        accessibilityLabel = String(localized: "Live stream \(embed.displayLabel)")
        let still = renderingMode == .export
        picture.isHidden = still
        overlay.isHidden = still
        card.isHidden = !still
        card.text = "\(embed.displayLabel)\n" + String(localized: "Live stream")
        box.backgroundColor = still ? UIColor(white: 0.12, alpha: 1) : .black
        sizedWidth?.isActive = embed.size != nil
        fullWidth?.isActive = embed.size == nil
        setBox(picture: LiveStreamEmbedLayout.knownPicture(serverID: embed.serverID, name: embed.name))
        setNeedsUpdateProperties()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scrollObservation = nil
        guard window != nil else {
            // Off the window no update pass runs: stop here.
            player?.setActive(false)
            return
        }
        if let scrollView = enclosingScrollView {
            scrollObservation = scrollView.observe(\.contentOffset, options: []) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.setNeedsUpdateProperties() }
            }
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

    /// Reads the player, the scene phase and App Lock; scrolling and window moves ask again.
    override func updateProperties() {
        super.updateProperties()
        guard let embed, renderingMode != .export else { return }
        let showing = isShowingOnScreen && AppScenePhase.shared.phase == .active && !AppLockService.shared.isLocked
        if showing, player == nil, let root = AppRootEnvironment.near(self),
           let serverID = embed.serverID ?? root.opener.windowServerId {
            let player = root.liveStreamPlayer(serverId: serverID, name: embed.name, surface: "inline")
            player.attach(picture)
            self.player = player
        }
        guard let player else { return }
        player.setActive(showing)
        overlay.apply(LiveStreamStatus(player.phase, name: embed.name), showsDetail: box.bounds.height >= 140)
        accessibilityValue = LiveStreamStatus.kind(player.phase)
        if let size = player.pictureSize {
            LiveStreamEmbedLayout.remember(size, serverID: embed.serverID, name: embed.name)
            setBox(picture: size)
        }
    }

    /// Some of it shows: in a window, nothing it is in hidden or transparent, and inside the
    /// window and the visible part of every scroll view it is in. A scroll view's content inset
    /// is what lies under its bars or composer, so that part does not show.
    private var isShowingOnScreen: Bool {
        guard let window, bounds.width > 0, bounds.height > 0 else { return false }
        var visible = convert(bounds, to: window).intersection(window.bounds)
        var view: UIView? = self
        while let current = view, !visible.isEmpty {
            if current.isHidden || current.alpha <= 0.01 { return false }
            if let scrollView = current as? UIScrollView {
                let shown = scrollView.bounds.inset(by: scrollView.adjustedContentInset)
                guard shown.width > 0, shown.height > 0 else { return false }
                visible = visible.intersection(scrollView.convert(shown, to: window))
            }
            view = current.superview
        }
        return !visible.isEmpty
    }

    private var enclosingScrollView: UIScrollView? {
        var view = superview
        while let current = view {
            if let scrollView = current as? UIScrollView { return scrollView }
            view = current.superview
        }
        return nil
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

    /// Opens the stream's viewer: a tap, accessibility activation, and a host's Open button.
    @objc func openViewer() {
        guard let embed, renderingMode != .export, let root = AppRootEnvironment.near(self) else { return }
        root.opener.follow(.pane(PaneLink(server: nil, route: .stream(embed.name)), sourceServerID: embed.serverID))
    }

    override func accessibilityActivate() -> Bool {
        openViewer()
        return true
    }
}
