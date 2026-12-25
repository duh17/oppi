import UIKit

/// What a stream's viewer reaches on its server besides the picture: Stop and Resume, and the
/// server's pins. `LiveStreamScreens` builds it from the viewer's server.
@MainActor
struct LiveStreamControls {
    /// Pauses (`true`, Stop Stream) or resumes the stream; throws the server's refusal.
    var setPaused: @MainActor (Bool) async throws -> Void
    /// The server's pins and the client that changes them; nil where the server keeps none.
    var pins: @MainActor () -> (store: PinStore, api: APIClient)?
    /// Opens the stream's viewer again: Picture in Picture's Restore after this one went away.
    var reopen: @MainActor () -> Void
}

/// A live stream's viewer (`oppi://stream/<name>`): the picture full screen on iPhone and as a
/// pane on iPad, aspect-fit at the stream's own size, with pinch zoom and a double tap to 2×.
///
/// The bar's Picture in Picture button hands the stream to the floating window
/// (`LiveStreamPictureInPicture`), where it keeps playing after the viewer goes; the viewer says
/// so in place of the picture meanwhile. Where the device has no Picture in Picture (some Macs),
/// the button does not show.
///
/// The bar's speaker mutes and unmutes the stream's sound; it shows while the publish carries
/// audio, which the viewer plays from the start.
///
/// The bar's … menu pins the stream and stops it. Stop Stream asks first, then pauses the
/// stream on the server: its publish ends and the producer is refused until Resume, which shows
/// in place of the picture while it is stopped. Both only ask the server; the picture follows
/// what the stream's socket says, so a stop or resume from anywhere shows the same way. Nothing
/// spins while they wait: the control that asked is unavailable until the server answers.
///
/// It streams only while it shows in its own window's active, unlocked scene
/// (`LiveStreamPlayer.setActive`),
/// or, with its sound on, while that scene is in the background or locked: then it listens, with
/// no picture. It never names a producer, only the stream.
@MainActor
final class LiveStreamViewController: UIViewController {
    private enum Request { case stopping, resuming }

    private let player: LiveStreamPlayer
    private let controls: LiveStreamControls
    private let picture = LiveStreamPictureView()
    private let overlay = LiveStreamStatusOverlay(compact: false)
    private let retryButton = UIButton(configuration: .borderedProminent())
    private let resumeButton = UIButton(configuration: .borderedProminent())
    private var appeared = false
    /// A Stop or Resume the server has not answered yet.
    private var request: Request?

    /// Pin Stream or Unpin Stream, and Stop Stream while there is a stream to stop, read when
    /// the menu opens.
    private lazy var moreItem: UIBarButtonItem = {
        let item = UIBarButtonItem(
            title: String(localized: "More"), image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: [makeMenuElement()])
        )
        item.accessibilityIdentifier = "liveStream.more"
        return item
    }()

    /// Mutes or unmutes the stream's sound.
    private lazy var soundItem: UIBarButtonItem = {
        let item = UIBarButtonItem(primaryAction: UIAction(
            title: String(localized: "Mute"), image: UIImage(systemName: "speaker.wave.2.fill")
        ) { [weak self] _ in self?.toggleSound() })
        item.accessibilityIdentifier = "liveStream.sound"
        return item
    }()

    /// Starts Picture in Picture, or closes it while it shows this stream.
    private lazy var pictureInPictureItem: UIBarButtonItem = {
        let item = UIBarButtonItem(primaryAction: UIAction(
            title: String(localized: "Picture in Picture"), image: UIImage(systemName: "pip.enter")
        ) { [weak self] _ in self?.togglePictureInPicture() })
        item.accessibilityIdentifier = "liveStream.pictureInPicture"
        return item
    }()

    init(player: LiveStreamPlayer, controls: LiveStreamControls) {
        self.player = player
        self.controls = controls
        super.init(nibName: nil, bundle: nil)
        title = player.name
        navigationItem.largeTitleDisplayMode = .never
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
        resumeButton.accessibilityIdentifier = "liveStream.resume"
        resumeButton.addAction(UIAction { [weak self] _ in
            Task { await self?.resumeStream() }
        }, for: .primaryActionTriggered)
        for subview in [picture, overlay, retryButton, resumeButton] as [UIView] {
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
            resumeButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            resumeButton.topAnchor.constraint(equalTo: overlay.centerYAnchor, constant: 56),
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

    /// Reads the player, its window's scene phase, App Lock, and the server's pins: observation
    /// runs this again when any changes.
    override func updateProperties() {
        super.updateProperties()
        let scene = viewIfLoaded?.window?.windowScene
        let sceneShows = AppScenePhase.shared.phase(of: scene) == .active && !AppLockService.shared.isLocked
        player.setActive(appeared && sceneShows, inBackground: appeared && !sceneShows)
        let inPictureInPicture = player.isInPictureInPicture
        let status = LiveStreamStatus(player.phase, name: player.name, inPictureInPicture: inPictureInPicture)
        overlay.apply(status, showsDetail: true)
        retryButton.isHidden = !status.retries
        var resume = UIButton.Configuration.borderedProminent()
        resume.title = request == .resuming ? String(localized: "Resuming\u{2026}") : String(localized: "Resume")
        resumeButton.configuration = resume
        resumeButton.isHidden = !status.resumes
        resumeButton.isEnabled = request == nil
        picture.accessibilityLabel = String(localized: "Live stream \(player.name)")
        picture.accessibilityValue = status.pill ?? status.message
        overlay.accessibilityValue = LiveStreamStatus.kind(player.phase)
        pictureInPictureItem.image = UIImage(systemName: inPictureInPicture ? "pip.exit" : "pip.enter")
        pictureInPictureItem.accessibilityLabel = inPictureInPicture
            ? String(localized: "Close Picture in Picture") : String(localized: "Picture in Picture")
        let muted = player.isMuted
        soundItem.image = UIImage(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        soundItem.accessibilityLabel = muted ? String(localized: "Unmute") : String(localized: "Mute")
        // The … holds Pin and Stop: it shows while either has something to offer.
        let offersMenu = status.stops || controls.pins() != nil
        moreItem.isEnabled = request == nil
        let items = (offersMenu ? [moreItem] : [])
            + (LiveStreamPictureInPicture.isSupported ? [pictureInPictureItem] : [])
            + (player.hasAudio ? [soundItem] : [])
        if navigationItem.rightBarButtonItems?.elementsEqual(items, by: ===) != true {
            navigationItem.rightBarButtonItems = items
        }
    }

    // MARK: Sound

    func toggleSound() {
        player.setMuted(!player.isMuted)
    }

    // MARK: Picture in Picture

    func togglePictureInPicture() {
        let pictureInPicture = LiveStreamPictureInPicture.shared
        if player.isInPictureInPicture {
            pictureInPicture.stop()
            return
        }
        pictureInPicture.start(
            player: player,
            picture: picture,
            sourceShows: { [weak self] in self?.appeared == true && self?.viewIfLoaded?.window != nil },
            reopen: controls.reopen
        )
    }

    // MARK: Menu

    private func makeMenuElement() -> UIDeferredMenuElement {
        UIDeferredMenuElement.uncached { [weak self] completion in
            MainActor.assumeIsolated { completion(self?.menuElements() ?? []) }
        }
    }

    /// The … menu as it is now: Pin Stream or Unpin Stream where the server keeps pins, and Stop
    /// Stream while there is a stream to stop.
    func menuElements() -> [UIMenuElement] {
        var elements: [UIMenuElement] = []
        if let (pins, api) = controls.pins() {
            let toggle = PinMenu.toggle(
                route: .stream(player.name),
                titles: (String(localized: "Pin Stream"), String(localized: "Unpin Stream")),
                identifiers: ("liveStream.menu.pin", "liveStream.menu.unpin"),
                pins: pins, api: api, view: view
            )
            elements.append(UIMenu(options: .displayInline, children: [toggle.action]))
        }
        if LiveStreamStatus(player.phase, name: player.name).stops, request == nil {
            let stop = UIAction(
                title: String(localized: "Stop Stream"),
                image: UIImage(systemName: "stop.circle"),
                attributes: .destructive
            ) { [weak self] _ in self?.confirmStop() }
            stop.accessibilityIdentifier = "liveStream.stop"
            elements.append(UIMenu(options: .displayInline, children: [stop]))
        }
        return elements
    }

    // MARK: Stop and Resume

    /// Stop Stream asks first: it ends the producer's publish, and the producer stays refused
    /// until someone resumes the stream.
    private func confirmStop() {
        Confirmation(
            title: String(localized: "Stop \(player.name)?"),
            message: String(localized: "The program publishing to it is disconnected and refused until you resume the stream."),
            actionTitle: String(localized: "Stop Stream"),
            actionIdentifier: "liveStream.stop.confirm"
        ).present(from: self, anchor: nil, barItem: moreItem) { [weak self] in
            Task { await self?.stopStream() }
        }
    }

    /// Pauses the stream on its server. The picture shows Stopped once the stream's socket says
    /// so; a refusal says why.
    func stopStream() async {
        await send(.stopping, failure: String(localized: "Couldn\u{2019}t Stop Stream"))
    }

    /// Resumes the stream on its server; the picture follows its socket, to Not live until the
    /// producer publishes again.
    func resumeStream() async {
        await send(.resuming, failure: String(localized: "Couldn\u{2019}t Resume Stream"))
    }

    private func send(_ next: Request, failure: String) async {
        guard request == nil else { return }
        request = next
        setNeedsUpdateProperties()
        do {
            try await controls.setPaused(next == .stopping)
        } catch {
            errorAlerts.show(title: failure, message: error.localizedDescription)
        }
        request = nil
        setNeedsUpdateProperties()
    }
}
