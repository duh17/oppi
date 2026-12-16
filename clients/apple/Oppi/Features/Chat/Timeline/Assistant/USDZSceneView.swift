import UIKit

/// How far the inspect gestures have turned, zoomed, and moved a USDZ model.
/// Apple's `CameraControls` is one mode at a time (orbit *or* pan *or*
/// dolly); inspect uses 1-finger orbit, pinch zoom, and 2-finger pan together,
/// so `USDZSceneView` owns the gestures and hands the canvas this value.
struct USDZInspectPose: Equatable {
    static let maximumPitch: Float = 1.2
    static let zoomRange: ClosedRange<Float> = 0.35...3
    static let maximumPan: Float = 1.6

    var yaw: Float = 0
    var pitch: Float = 0
    var zoom: Float = 1
    var pan: SIMD2<Float> = .zero

    mutating func orbit(by translation: CGPoint) {
        yaw += Float(translation.x) * 0.01
        pitch -= Float(translation.y) * 0.01
        clamp()
    }

    mutating func pan(by translation: CGPoint) {
        pan += SIMD2(Float(translation.x) * 0.004, Float(-translation.y) * 0.004)
        clamp()
    }

    /// `startZoom` is the zoom when the pinch began; `scale` is its cumulative scale.
    mutating func zoom(from startZoom: Float, scale: CGFloat) {
        zoom = startZoom * Float(scale)
        clamp()
    }

    private mutating func clamp() {
        pitch = min(Self.maximumPitch, max(-Self.maximumPitch, pitch))
        zoom = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, zoom))
        pan = SIMD2(
            min(Self.maximumPan, max(-Self.maximumPan, pan.x)),
            min(Self.maximumPan, max(-Self.maximumPan, pan.y))
        )
    }
}

/// A 3D model on screen: the SwiftUI `USDZRealityCanvas` (the one island
/// RealityKit needs) with the UIKit inspect gestures, the info row (size and
/// triangle count), the play/pause control for an animated model, and
/// accessibility around it. The inline card, the full-screen controller, and
/// the file viewer all mount this.
///
/// RealityView redraws every frame for as long as it exists, even for a still
/// scene, and has no pause. So the canvas lives only while it can change:
/// - Off screen (out of a window, or scrolled outside it, which the enclosing
///   scroll view's offset tells) the canvas is removed and loads again, pose
///   kept and animation from the start, when it comes back.
/// - On screen but idle (no gestures, no animation playing) it is replaced
///   by a still of its last frame. Interact or Play brings the live canvas
///   back, the still covering it until the model has loaded.
/// In the background the animation pauses.
@MainActor
final class USDZSceneView: UIView, UIGestureRecognizerDelegate {
    /// Called on the main actor when RealityKit cannot load the file.
    var onLoadFailed: (() -> Void)?

    /// Whether the gestures act. Off, touches fall through to whatever scrolls
    /// beneath (the chat).
    var isInteractive = false {
        didSet {
            for recognizer in gestureRecognizers ?? [] { recognizer.isEnabled = isInteractive }
            guard isInteractive != oldValue else { return }
            if isInteractive { thaw() } else { scheduleFreeze() }
        }
    }

    private(set) var pose = USDZInspectPose() {
        didSet {
            guard pose != oldValue else { return }
            updateCanvas()
        }
    }

    /// Taller than wide, so the camera fits the model to the width.
    private var isPortrait = false {
        didSet {
            guard isPortrait != oldValue else { return }
            updateCanvas()
        }
    }

    private var fileURL: URL?
    private var host: USDZRealityCanvasHost?
    private var pinchStartZoom: Float = 1
    private var canvasGeneration = 0
    /// The last frame, shown instead of an idle canvas.
    private var still: UIImageView?
    /// The canvas is loading again behind the still.
    private var isThawing = false
    private var freezeTask: Task<Void, Never>?
    /// What the loaded model said about itself; kept while it is a still.
    private var isLoaded = false
    private var hasAnimation = false
    private let playback = Model3DPlayback()
    private let infoLabel = UILabel()
    private let playPauseButton = UIButton(type: .system)
    /// The canvas as one VoiceOver element; this view is a container so the
    /// info row and the play control stay reachable beside it.
    private lazy var canvasElement: UIAccessibilityElement = {
        let element = UIAccessibilityElement(accessibilityContainer: self)
        element.accessibilityTraits = .allowsDirectInteraction
        element.accessibilityHint = String(localized: "Drag to orbit, pinch to zoom, two fingers to pan")
        return element
    }()
    /// The nearest scroll view's offset: scrolling moves this view on and off screen.
    private var scrollObservation: NSKeyValueObservation?
    private var isAppInForeground = UIApplication.shared.applicationState != .background
    nonisolated(unsafe) private var backgroundObserver: NSObjectProtocol?
    nonisolated(unsafe) private var foregroundObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        let orbit = UIPanGestureRecognizer(target: self, action: #selector(handleOrbit(_:)))
        orbit.minimumNumberOfTouches = 1
        orbit.maximumNumberOfTouches = 1
        orbit.name = "usdz-orbit"
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.name = "usdz-pan"
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.name = "usdz-zoom"
        pan.delegate = self
        pinch.delegate = self
        for recognizer in [orbit, pan, pinch] {
            recognizer.isEnabled = false
            addGestureRecognizer(recognizer)
        }

        setUpOverlay()
        updateAccessibilityElements()
        // "queue: .main" so backgrounding posted from any thread runs this
        // view's main-actor work on the main thread; a selector observer would
        // run it on the posting thread and trap in `MainActor.assumeIsolated`.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.appDidEnterBackground() }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.appWillEnterForeground() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    /// Loads `fileURL` in a fresh canvas with the pose reset.
    func show(fileURL: URL) {
        clear()
        self.fileURL = fileURL
        pose = USDZInspectPose()
        installCanvasIfPossible()
    }

    /// Removes the canvas and its still; the file is no longer shown.
    func clear() {
        removeCanvas()
        removeStill()
        isThawing = false
        isLoaded = false
        hasAnimation = false
        infoLabel.isHidden = true
        playPauseButton.isHidden = true
        updateAccessibilityElements()
        fileURL = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        observeEnclosingScroll()
        updateOnScreen()
    }

    private func observeEnclosingScroll() {
        scrollObservation = nil
        guard window != nil else { return }
        var ancestor = superview
        while let view = ancestor {
            if let scroll = view as? UIScrollView {
                scrollObservation = scroll.observe(\.contentOffset) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.updateOnScreen() }
                }
                return
            }
            ancestor = view.superview
        }
    }

    /// Any part of this view inside its window.
    private var isOnScreen: Bool {
        guard let window, !isHidden else { return false }
        return convert(bounds, to: window).intersects(window.bounds)
    }

    private func updateOnScreen() {
        if isOnScreen {
            installCanvasIfPossible()
        } else {
            removeCanvas()
        }
        playback.isOnScreen = isOnScreen && isAppInForeground
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvasElement.accessibilityFrameInContainerSpace = bounds
        isPortrait = bounds.height > bounds.width
        updateOnScreen()
        // A still is one size; a new size needs the live canvas.
        if let still, !isThawing, still.image?.size != bounds.size { thaw() }
    }

    private func updateCanvas() {
        guard let fileURL else { return }
        host?.show(fileURL: fileURL, pose: pose, isPortrait: isPortrait)
    }

    // MARK: Accessibility

    override var accessibilityLabel: String? {
        get { canvasElement.accessibilityLabel }
        set { canvasElement.accessibilityLabel = newValue }
    }

    private func updateAccessibilityElements() {
        accessibilityElements = [canvasElement] + [infoLabel, playPauseButton].filter { !$0.isHidden }
    }

    // MARK: Overlay

    private func setUpOverlay() {
        let palette = ThemeRuntimeState.currentPalette()
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        infoLabel.font = UIFont.monospacedDigitSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .caption2).pointSize,
            weight: .regular
        )
        infoLabel.adjustsFontForContentSizeCategory = true
        infoLabel.textColor = palette.comment
        infoLabel.numberOfLines = 1
        infoLabel.adjustsFontSizeToFitWidth = true
        infoLabel.minimumScaleFactor = 0.75
        infoLabel.isHidden = true
        infoLabel.accessibilityIdentifier = "model3D.info"
        addSubview(infoLabel)

        var configuration = UIButton.Configuration.bordered()
        configuration.buttonSize = .small
        configuration.cornerStyle = .capsule
        playPauseButton.configuration = configuration
        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.isHidden = true
        playPauseButton.accessibilityIdentifier = "model3D.playPause"
        playPauseButton.addAction(UIAction { [weak self] _ in self?.togglePlayback() }, for: .touchUpInside)
        addSubview(playPauseButton)

        let guide = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            infoLabel.topAnchor.constraint(equalTo: guide.topAnchor, constant: 10),
            infoLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 12),
            infoLabel.trailingAnchor.constraint(lessThanOrEqualTo: playPauseButton.leadingAnchor, constant: -8),
            playPauseButton.centerYAnchor.constraint(equalTo: infoLabel.centerYAnchor),
            playPauseButton.topAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor, constant: 6),
            playPauseButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -10),
        ])
        updatePlayPauseButton()
    }

    private func showLoaded(_ info: Model3DInfo) {
        isLoaded = true
        hasAnimation = playback.hasAnimation
        infoLabel.text = info.summary
        infoLabel.isHidden = false
        playPauseButton.isHidden = !hasAnimation
        updatePlayPauseButton()
        updateAccessibilityElements()
        if isThawing {
            isThawing = false
            // Give RealityKit a frame before the still comes off.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                self?.removeStill()
            }
        }
        scheduleFreeze()
    }

    private func togglePlayback() {
        playback.setWantsPlaying(!playback.wantsPlaying)
        updatePlayPauseButton()
        if playback.wantsPlaying { thaw() } else { scheduleFreeze() }
    }

    private func updatePlayPauseButton() {
        let playing = playback.wantsPlaying
        playPauseButton.configuration?.image = UIImage(systemName: playing ? "pause.fill" : "play.fill")
        playPauseButton.accessibilityLabel = playing
            ? String(localized: "Pause animation")
            : String(localized: "Play animation")
    }

    private func appDidEnterBackground() {
        isAppInForeground = false
        updateOnScreen()
    }

    private func appWillEnterForeground() {
        isAppInForeground = true
        updateOnScreen()
    }

    // MARK: Still

    /// Nothing on the canvas can change: no gestures, no animation playing.
    private var isIdle: Bool {
        isLoaded && !isInteractive && !(hasAnimation && playback.wantsPlaying)
    }

    /// Swaps an idle, loaded canvas for a still of its frame once it has drawn.
    private func scheduleFreeze() {
        freezeTask?.cancel()
        guard isIdle, host != nil, still == nil else { return }
        freezeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled, self.isIdle, self.isOnScreen,
                  let host = self.host, let image = Self.frame(of: host.view) else { return }
            self.showStill(image)
            self.removeCanvas()
        }
    }

    /// The view's current pixels, or nil when they are empty (nothing drawn yet).
    private static func frame(of view: UIView) -> UIImage? {
        guard view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
        }
        // Sample a thumbnail: a clear canvas means RealityKit has not drawn.
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let cgImage = image.cgImage,
                  let context = CGContext(
                      data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                      bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return stride(from: 3, to: buffer.count, by: 4).contains { buffer[$0] > 0 }
        }
        return drew ? image : nil
    }

    private func showStill(_ image: UIImage) {
        removeStill()
        let still = UIImageView(image: image)
        still.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(still, belowSubview: infoLabel)
        NSLayoutConstraint.activate([
            still.leadingAnchor.constraint(equalTo: leadingAnchor),
            still.trailingAnchor.constraint(equalTo: trailingAnchor),
            still.topAnchor.constraint(equalTo: topAnchor),
            still.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        self.still = still
    }

    private func removeStill() {
        still?.removeFromSuperview()
        still = nil
    }

    /// Brings the live canvas back under the still, which leaves once it loads.
    private func thaw() {
        freezeTask?.cancel()
        guard still != nil, host == nil else { return }
        isThawing = true
        installCanvasIfPossible()
    }

    // MARK: Canvas

    private func installCanvasIfPossible() {
        guard host == nil, let fileURL, isOnScreen, still == nil || isThawing else { return }
        // A canvas removed off screen may still finish or fail its load; only
        // the current one speaks.
        canvasGeneration += 1
        let generation = canvasGeneration
        let host = USDZRealityCanvasHost(
            fileURL: fileURL,
            pose: pose,
            isPortrait: isPortrait,
            onLoaded: { [weak self] info, entity in
                guard let self, self.canvasGeneration == generation, self.host != nil else { return }
                self.playback.attach(to: entity)
                self.showLoaded(info)
            },
            onLoadFailed: { [weak self] in
                guard let self, self.canvasGeneration == generation, self.host != nil else { return }
                self.onLoadFailed?()
            }
        )
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        // The gestures live on this view, so the canvas takes no touches.
        host.view.isUserInteractionEnabled = false
        let parent = nearestViewController
        parent?.addChild(host)
        addSubview(host.view)
        sendSubviewToBack(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if let parent { host.didMove(toParent: parent) }
        self.host = host
    }

    /// The canvas goes; the info row, the play control and any still stay.
    private func removeCanvas() {
        freezeTask?.cancel()
        playback.detach()
        guard let host else { return }
        canvasGeneration += 1
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
        self.host = nil
    }

    // MARK: Gestures

    @objc private func handleOrbit(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        pose.orbit(by: translation)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        pose.pan(by: translation)
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began { pinchStartZoom = pose.zoom }
        pose.zoom(from: pinchStartZoom, scale: gesture.scale)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer.name == "usdz-zoom" && other.name == "usdz-pan"
            || gestureRecognizer.name == "usdz-pan" && other.name == "usdz-zoom"
    }
}
