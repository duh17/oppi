import UIKit

/// Unified zoomable image viewer with share/save actions.
///
/// Presented as a large detent sheet so it matches the app's slide-down
/// dismissal behavior used by other "full-screen" previews.
final class FullScreenImageViewController: UIViewController {
    enum PresentationMode {
        case sheet
        case embedded(onDismiss: @MainActor @Sendable () -> Void)
        /// The page of a file viewer, whose bar has Back, the name and Share, and which takes the swipes.
        case page
    }

    private let image: UIImage
    private let presentationMode: PresentationMode
    private let addToChatDestination: ComposerCanvasDestination?
    private let originalImageData: Data?
    private var palette: ThemePalette
    private let scrollView = UIScrollView()
    private let imageView: ZoomablePictureView
    private var swipeDismissHandler: HorizontalBackSwipeGestureInstaller?
    private var annotateButton: UIButton?
    private var savedFeedbackLabel: UILabel?
    private(set) var didDismissAfterCanvasDeliveryForTesting = false
    nonisolated(unsafe) private var themeObserver: NSObjectProtocol?

    init(
        image: UIImage,
        presentationMode: PresentationMode = .sheet,
        addToChatDestination: ComposerCanvasDestination? = nil,
        originalImageData: Data? = nil
    ) {
        self.image = image
        self.presentationMode = presentationMode
        self.addToChatDestination = addToChatDestination
        self.originalImageData = originalImageData
        self.palette = ThemeRuntimeState.currentThemeID().palette
        self.imageView = ZoomablePictureView(image: image)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = backdrop
        // "queue: .main" so a theme change posted from any thread runs this
        // screen's main-actor work on the main thread instead of trapping.
        themeObserver = NotificationCenter.default.addObserver(
            forName: .oppiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleThemeChangeNotification() }
        }

        if !isPage {
            setupNavigationChrome()
            setupSwipeDismiss()
        }
        setupScrollView()
        setupImageView()
        setupConstraints()
        setupDoubleTap()
        setupFloatingAnnotateButton()
    }

    // MARK: - Setup

    private var isPage: Bool {
        if case .page = presentationMode { true } else { false }
    }

    /// A page has its file viewer's ground, so the bar stands on the same one.
    private var backdrop: UIColor { isPage ? palette.ui.bg : palette.ui.bgDark }

    private var dismissMode: FullScreenViewerNavigationChrome.DismissMode {
        switch presentationMode {
        case .sheet:
            return .modal
        case .embedded, .page:
            return .embedded
        }
    }

    private func setupNavigationChrome() {
        navigationItem.leftBarButtonItem = FullScreenViewerNavigationChrome.makeDismissButton(
            mode: dismissMode,
            target: self,
            action: #selector(dismissTapped),
            palette: palette,
            accessibilityIdentifier: dismissMode == .embedded
                ? "fullscreen-image.back"
                : "fullscreen-image.dismiss"
        )

        let shareButton = UIBarButtonItem(
            image: UIImage(systemName: "square.and.arrow.up"),
            style: .plain,
            target: self,
            action: #selector(shareTapped)
        )
        shareButton.accessibilityLabel = "Share"
        shareButton.tintColor = palette.ui.fgDim
        let saveButton = UIBarButtonItem(
            image: Self.saveIcon,
            style: .plain,
            target: self,
            action: #selector(saveTapped(_:))
        )
        saveButton.accessibilityLabel = "Save"
        saveButton.tintColor = palette.ui.fgDim
        // Share is the trailing-most action in this bar.
        navigationItem.rightBarButtonItems = [shareButton, saveButton]

        // No custom UINavigationBarAppearance — iOS 26 Liquid Glass renders
        // bar items as floating glass pills. See FullScreenViewerChrome.
    }

    private func setupSwipeDismiss() {
        let handler = HorizontalBackSwipeGestureInstaller(
            onBack: { [weak self] in
                self?.performDismiss()
            },
            direction: dismissMode.gestureDirection
        )
        handler.install(on: view)
        swipeDismissHandler = handler
    }

    private func setupScrollView() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.delegate = self
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.backgroundColor = backdrop
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)
    }

    private func setupImageView() {
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = String(localized: "Image")
        imageView.accessibilityTraits = [.image, .supportsZoom]
        imageView.accessibilityIdentifier = "imageViewer.picture"
        imageView.onZoom = { [weak self] zoomsIn in self?.zoom(in: zoomsIn) ?? false }
        scrollView.addSubview(imageView)
    }

    /// The scale at which the picture fills the width: more than 1 for one taller than the screen's shape.
    private var fillWidthScale: CGFloat {
        let (picture, room) = (image.size, scrollView.bounds.size)
        guard picture.width > 0, picture.height > 0, room.width > 0, room.height > 0 else { return 1 }
        return max(1, (room.width / picture.width) / min(room.width / picture.width, room.height / picture.height))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // A very long picture is a thread at fit: it must reach a size it can be read at.
        scrollView.maximumZoomScale = max(5, fillWidthScale * 3)
    }

    /// VoiceOver's zoom: a step in or out around the middle of what shows. False at the end of the way.
    private func zoom(in zoomsIn: Bool) -> Bool {
        let scale = scrollView.zoomScale * (zoomsIn ? 1.5 : 1 / 1.5)
        let next = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, scale))
        guard next != scrollView.zoomScale else { return false }
        scrollView.setZoomScale(next, animated: DoubleTapZoom.shouldAnimate())
        return true
    }

    private func setupConstraints() {
        NSLayoutConstraint.activate([
            // Top pinned to view edge (not safe area) so content extends behind
            // the navigation bar's Liquid Glass pills. See FullScreenViewerChrome.
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            // Pin all edges so contentLayoutGuide gets a deterministic content size
            // (equal to the viewport at zoomScale = 1). Center-only constraints can
            // leave content geometry underconstrained, causing the image to render
            // offset (top-left clipped) on first presentation.
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])
    }

    private func setupDoubleTap() {
        DoubleTapZoom.install(on: scrollView, target: self, action: #selector(handleDoubleTap(_:)))
    }

    private func setupFloatingAnnotateButton() {
        if let annotateButton {
            FullScreenFloatingControlChrome.updateStandaloneButton(annotateButton, palette: palette)
            return
        }
        let button = FullScreenFloatingControlChrome.makeStandaloneButton(
            systemImage: PaperMarkupCanvasSession.AnnotateAction.systemImage,
            accessibilityLabel: PaperMarkupCanvasSession.AnnotateAction.title,
            accessibilityIdentifier: PaperMarkupCanvasSession.AnnotateAction.imageViewerIdentifier,
            palette: palette
        )
        button.addTarget(self, action: #selector(annotateTapped), for: .touchUpInside)
        annotateButton = button
        view.addSubview(button)
        FullScreenFloatingControlChrome.pinStandaloneButton(button, to: view, leading: true)
        view.bringSubviewToFront(button)
    }

    private func handleThemeChangeNotification() {
        let themeID = ThemeRuntimeState.currentThemeID()
        palette = themeID.palette
        let interfaceStyle: UIUserInterfaceStyle = themeID.preferredColorScheme == .light ? .light : .dark
        overrideUserInterfaceStyle = interfaceStyle
        if !isPage {
            navigationController?.overrideUserInterfaceStyle = interfaceStyle
            navigationController?.view.backgroundColor = palette.ui.bgDark
            setupNavigationChrome()
        }
        view.backgroundColor = backdrop
        scrollView.backgroundColor = backdrop
        setupFloatingAnnotateButton()

        if let savedFeedbackLabel {
            savedFeedbackLabel.textColor = palette.ui.fg
            savedFeedbackLabel.backgroundColor = ThemeSurfaceStyle.resolve(.opaqueCard, palette: palette).fill
            savedFeedbackLabel.layer.borderColor = palette.ui.comment
                .withAlphaComponent(0.25).cgColor
        }
    }

    // MARK: - Actions

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        toggleZoom(at: gesture.location(in: imageView))
    }

    private func toggleZoom(at pointInImage: CGPoint, animated: Bool? = nil) {
        DoubleTapZoom.toggle(
            in: scrollView,
            tapInContent: pointInImage,
            fitScale: scrollView.minimumZoomScale,
            zoomedScale: max(DoubleTapZoom.magnification, fillWidthScale),
            animated: animated
        )
    }

    @objc private func dismissTapped() {
        performDismiss()
    }

    private func performDismiss() {
        switch presentationMode {
        case .sheet:
            dismiss(animated: true)
        case .embedded(let onDismiss):
            onDismiss()
        case .page:
            break
        }
    }

    @objc private func annotateTapped() {
        presentAnnotate()
    }

    /// The opener's destination wins; a picture page finds its chat when
    /// Annotate is tapped, as a sheet fixes it when it opens.
    private func annotateDestination() -> ComposerCanvasDestination? {
        if let addToChatDestination { return addToChatDestination }
        return isPage ? ComposerCanvasDestinationResolver.resolve(from: self) : nil
    }

    private func presentAnnotate() {
        // Present from this viewer so the lock of the page that holds it is
        // seen in its parent chain, as for other sheets.
        PaperMarkupCanvasHostController.present(
            image: PaperMarkupCanvasSession.copiedImage(from: image),
            from: self,
            destination: annotateDestination(),
            onDeliveryAccepted: { [weak self] in
                self?.handleAnnotateDeliveryAccepted()
            }
        )
    }

    private func handleAnnotateDeliveryAccepted() {
        didDismissAfterCanvasDeliveryForTesting = true
        presentingViewController?.dismiss(animated: true)
    }

    func makeAnnotateHostForTesting() -> PaperMarkupCanvasHostController {
        PaperMarkupCanvasHostController.makeFullScreenController(
            image: PaperMarkupCanvasSession.copiedImage(from: image),
            destination: annotateDestination(),
            onDeliveryAccepted: { [weak self] in
                self?.handleAnnotateDeliveryAccepted()
            }
        )
    }

    @objc private func shareTapped() {
        guard let pngData = image.pngData() else { return }
        let content = FileShareService.ShareableContent.imageData(pngData, filename: "image.png")
        Task {
            await FileSharePresenter.shareDefault(content, from: self)
        }
    }

    @objc private func saveTapped(_: UIBarButtonItem) {
        saveToPhotos()
    }

    private static var saveIcon: UIImage? { UIImage(systemName: "square.and.arrow.down") }

    /// Save for the bar of the file viewer this is a page of.
    private(set) lazy var saveAction: UIAction = {
        let save = UIAction(title: String(localized: "Save to Photos"), image: Self.saveIcon) { [weak self] _ in self?.saveToPhotos() }
        save.accessibilityIdentifier = "fileViewer.savePhoto"
        return save
    }()

    private func saveToPhotos() {
        if let originalImageData {
            PhotoLibrarySaver.save(data: originalImageData)
        } else {
            PhotoLibrarySaver.save(image)
        }
        showSavedFeedback()
    }

    private func showSavedFeedback() {
        // Remove existing feedback if any.
        savedFeedbackLabel?.removeFromSuperview()

        let label = InsetFeedbackLabel()
        label.text = "Saved"
        label.font = AppFont.systemFeedbackMedium
        label.adjustsFontForContentSizeCategory = true
        label.textColor = palette.ui.fg
        label.textAlignment = .center
        label.backgroundColor = ThemeSurfaceStyle.resolve(.opaqueCard, palette: palette).fill
        label.layer.cornerRadius = 8
        label.layer.borderWidth = 1
        label.layer.borderColor = palette.ui.comment.withAlphaComponent(0.25).cgColor
        label.clipsToBounds = true
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        savedFeedbackLabel = label

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                constant: -(FullScreenFloatingControlChrome.bottomPadding
                    + FullScreenFloatingControlChrome.controlSize
                    + 8)
            ),
            // 80 x 32 at the standard text size; the label grows with its text and insets.
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            label.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -32),
        ])

        UIView.animate(withDuration: 0.3, delay: 1.5, options: []) {
            label.alpha = 0
        } completion: { _ in
            label.removeFromSuperview()
            if self.savedFeedbackLabel === label { self.savedFeedbackLabel = nil }
        }
    }
}

// MARK: - UIScrollViewDelegate

extension FullScreenImageViewController: UIScrollViewDelegate {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }
}

#if DEBUG
extension FullScreenImageViewController {
    func debugToggleZoomForTesting(at pointInImage: CGPoint) {
        toggleZoom(at: pointInImage, animated: false)
    }

    func debugAnnotateForTesting() {
        presentAnnotate()
    }

    var floatingAnnotateButtonForTesting: UIButton? {
        annotateButton
    }
}
#endif

// MARK: - Presentation Helper

@MainActor
final class ImagePreviewNavigationController: UINavigationController, UIAdaptivePresentationControllerDelegate {
    private var viewportRestoration: TimelineScrollCoordinator.ImagePreviewViewportRestoration?
    private var restorationScheduled = false
    private var presentationSucceeded = false

    func preserveTimelineViewport(from presenter: UIViewController) {
        viewportRestoration = TimelineScrollCoordinator.captureImagePreviewViewport(from: presenter)
        presentationController?.delegate = self
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        scheduleViewportRestoration()
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        scheduleViewportRestoration()
    }

    func presentationDidSucceed() {
        guard !presentationSucceeded, viewportRestoration != nil else { return }
        presentationSucceeded = true
        presentationController?.delegate = self
        viewportRestoration?.restore()
    }

    func presentationDidAbort() {
        guard !presentationSucceeded, let viewportRestoration else { return }
        self.viewportRestoration = nil
        viewportRestoration.cancel()
    }

    private func scheduleViewportRestoration() {
        guard !restorationScheduled, let viewportRestoration else { return }
        restorationScheduled = true
        self.viewportRestoration = nil

        if let transitionCoordinator {
            transitionCoordinator.animate(alongsideTransition: nil) { _ in
                Task { @MainActor in viewportRestoration.finish() }
            }
        } else {
            DispatchQueue.main.async {
                viewportRestoration.finish()
            }
        }
    }
}

@MainActor
enum ImagePreviewPresentationCoordinator {
    /// `page`: the screen that shows the image, when `presenter` is only what its window lets present.
    static func present(_ controller: UIViewController, from presenter: UIViewController, page: UIViewController? = nil) {
        guard Router.note(controller, from: page ?? presenter) else { return }
        let navigation = controller as? ImagePreviewNavigationController
        navigation?.preserveTimelineViewport(from: presenter)
        presenter.present(controller, animated: true) {
            navigation?.presentationDidSucceed()
        }
        navigation?.presentationController?.delegate = navigation

        // UIKit does not guarantee the presentation completion for a rejected
        // or interrupted attempt. Check the actual ownership relationship on
        // the next main turn and observe cancellation on a real transition.
        // Retain the navigation controller through this one-shot decision.
        // A rejected UIKit presentation may not retain it at all, while its
        // viewport-restoration token still owns logical freeze cleanup.
        DispatchQueue.main.async { [navigation] in
            guard let navigation else { return }
            let isPresented = navigation.presentingViewController != nil
                || navigation.viewIfLoaded?.window != nil
            guard isPresented else {
                navigation.presentationDidAbort()
                return
            }

            guard let transitionCoordinator = navigation.transitionCoordinator else {
                navigation.presentationDidSucceed()
                return
            }
            transitionCoordinator.animate(alongsideTransition: nil) { context in
                if context.isCancelled {
                    navigation.presentationDidAbort()
                } else {
                    navigation.presentationDidSucceed()
                }
            }
        }
    }
}

extension FullScreenImageViewController {
    /// Build a large-detent sheet controller with the app's standard
    /// slide-down dismissal affordance.
    static func makeSlideDownController(
        image: UIImage,
        prefersFullScreenOverlay: Bool = false,
        addToChatDestination: ComposerCanvasDestination? = nil
    ) -> UIViewController {
        let themeID = ThemeRuntimeState.currentThemeID()
        let viewer = FullScreenImageViewController(
            image: image,
            addToChatDestination: addToChatDestination
        )
        let navigation = ImagePreviewNavigationController(rootViewController: viewer)
        navigation.view.backgroundColor = themeID.palette.ui.bgDark

        if prefersFullScreenOverlay {
            navigation.modalPresentationStyle = .overFullScreen
            navigation.modalTransitionStyle = .coverVertical
        } else {
            navigation.modalPresentationStyle = .pageSheet
            if let sheet = navigation.sheetPresentationController {
                sheet.detents = [.large()]
                sheet.prefersGrabberVisible = true
            }
        }

        navigation.overrideUserInterfaceStyle = themeID.preferredColorScheme == .light ? .light : .dark
        return navigation
    }

    /// Present the image viewer from a specific presenter.
    static func present(image: UIImage, from presenter: UIViewController, page: UIViewController? = nil) {
        // Resolve before presenting. The sheet's later presenter chain is not
        // a reliable path back to the chat composer destination.
        let destination = ComposerCanvasDestinationResolver.resolve(from: presenter)
        if ChatReaderOpenLookup.open(
            .image(image),
            from: presenter
        ) {
            return
        }
        ImagePreviewPresentationCoordinator.present(
            makeSlideDownController(
                image: image,
                prefersFullScreenOverlay: AdaptiveWidth.windowIsWide(presenter.view),
                addToChatDestination: destination
            ),
            from: presenter,
            page: page
        )
    }

    /// Present the image viewer for `view`, from its own window.
    static func present(image: UIImage, near view: UIView) {
        guard let presenter = Router.presenter(near: view) else { return }
        present(image: image, from: presenter, page: view.nearestViewController)
    }
}

/// The picture, which VoiceOver zooms.
private final class ZoomablePictureView: UIImageView {
    var onZoom: ((_ zoomsIn: Bool) -> Bool)?

    override func accessibilityZoomIn(at _: CGPoint) -> Bool { onZoom?(true) ?? false }
    override func accessibilityZoomOut(at _: CGPoint) -> Bool { onZoom?(false) ?? false }
}

/// A label that pads its text, so a pill drawn from it keeps room around the text at any size.
private final class InsetFeedbackLabel: UILabel {
    private let insets = UIEdgeInsets(top: 7, left: 14, bottom: 7, right: 14)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines numberOfLines: Int) -> CGRect {
        let inner = super.textRect(forBounds: bounds.inset(by: insets), limitedToNumberOfLines: numberOfLines)
        return CGRect(
            x: inner.minX - insets.left, y: inner.minY - insets.top,
            width: inner.width + insets.left + insets.right, height: inner.height + insets.top + insets.bottom
        )
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + insets.left + insets.right, height: size.height + insets.top + insets.bottom)
    }
}
