import UIKit

/// A live stream's viewer (`oppi://stream/<name>`): the picture full screen on iPhone and as a
/// pane on iPad, aspect-fit at the stream's own size, with pinch zoom and a double tap to 2×.
/// View only: nothing here reaches the producer.
///
/// It streams only while it shows in an active, unlocked scene (`LiveStreamPlayer.setActive`);
/// it never names a producer, only the stream.
@MainActor
final class LiveStreamViewController: UIViewController {
    private let player: LiveStreamPlayer
    private let picture = LiveStreamPictureView()
    private let overlay = LiveStreamStatusOverlay(compact: false)
    private let retryButton = UIButton(configuration: .borderedProminent())
    private var appeared = false

    init(player: LiveStreamPlayer) {
        self.player = player
        super.init(nibName: nil, bundle: nil)
        title = player.name
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        picture.zoomEnabled = true
        picture.accessibilityIdentifier = "liveStream.picture"
        picture.isAccessibilityElement = true
        picture.accessibilityTraits = .image
        overlay.accessibilityIdentifier = "liveStream.status"
        var retry = UIButton.Configuration.borderedProminent()
        retry.title = String(localized: "Retry")
        retryButton.configuration = retry
        retryButton.accessibilityIdentifier = "liveStream.retry"
        retryButton.addAction(UIAction { [weak self] _ in self?.player.retry() }, for: .primaryActionTriggered)
        for subview in [picture, overlay, retryButton] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            picture.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            picture.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            picture.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: picture.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            retryButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            retryButton.topAnchor.constraint(equalTo: overlay.centerYAnchor, constant: 56),
        ])
        player.attach(picture)
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        appeared = true
        setNeedsUpdateProperties()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        appeared = false
        player.setActive(false)
    }

    /// Reads the player, the scene phase and App Lock: observation runs this again when any
    /// changes.
    override func updateProperties() {
        super.updateProperties()
        player.setActive(appeared && AppScenePhase.shared.phase == .active && !AppLockService.shared.isLocked)
        let status = LiveStreamStatus(player.phase, name: player.name)
        overlay.apply(status, showsDetail: true)
        retryButton.isHidden = !status.retries
        picture.accessibilityLabel = String(localized: "Live stream \(player.name)")
        picture.accessibilityValue = status.pill ?? status.message
        overlay.accessibilityValue = LiveStreamStatus.kind(player.phase)
    }
}
