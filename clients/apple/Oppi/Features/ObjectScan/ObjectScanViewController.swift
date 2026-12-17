#if !targetEnvironment(macCatalyst)
import AVFoundation
#endif
import UIKit

/// Scan Object in the composer's + menu: Apple's guided Object Capture, then an
/// on-device reconstruction to a USDZ at real-world scale that the composer
/// attaches like a picked file. Object Capture is iOS-only (a LiDAR iPhone or
/// iPad Pro); the Mac build compiles none of it and never offers the item.
@MainActor
enum ObjectScan {
    /// Whether this device can scan an object.
    static var isSupported: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        return ObjectScanModel.isDeviceSupported
        #endif
    }

    /// Asks for the camera when it has to, then covers `presenter` with the
    /// scan. `onScanned` gets the model and owns its folder from then on;
    /// `onFailure` gets what to tell the person. Cancel reports nothing.
    static func start(
        from presenter: UIViewController,
        onScanned: @escaping (ObjectScanResult) -> Void,
        onFailure: @escaping (String) -> Void
    ) {
        #if !targetEnvironment(macCatalyst)
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            present(from: presenter, onScanned: onScanned, onFailure: onFailure)
        case .notDetermined:
            Task { @MainActor [weak presenter] in
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                guard let presenter else { return }
                if granted {
                    present(from: presenter, onScanned: onScanned, onFailure: onFailure)
                } else {
                    showCameraDenied(from: presenter)
                }
            }
        case .restricted:
            onFailure(String(localized: "Camera access is restricted on this device, so Oppi can't scan an object."))
        default:
            showCameraDenied(from: presenter)
        }
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private static func present(
        from presenter: UIViewController,
        onScanned: @escaping (ObjectScanResult) -> Void,
        onFailure: @escaping (String) -> Void
    ) {
        let folder: ObjectScanFolder
        do {
            folder = try ObjectScanFolder.make()
        } catch {
            onFailure(error.localizedDescription)
            return
        }
        let controller = ObjectScanViewController(folder: folder) { outcome in
            switch outcome {
            case .scanned(let scan): onScanned(scan)
            case .failed(let message): onFailure(message)
            case .cancelled: break
            }
        }
        // Over full screen keeps the composer's presenter in the window, as
        // the composer's other pickers do.
        controller.modalPresentationStyle = .overFullScreen
        presenter.present(controller, animated: true)
    }

    private static func showCameraDenied(from presenter: UIViewController) {
        Confirmation(
            title: String(localized: "Camera Access Needed"),
            message: String(localized: "Allow camera access in Settings to scan an object."),
            actionTitle: String(localized: "Open Settings"),
            style: .alert,
            isDestructive: false,
            prefersAction: true
        ).present(from: presenter, anchor: nil) { [weak presenter] in
            guard let presenter,
                  let opener = AppRootEnvironment.near(presenter)?.opener,
                  let url = URL(string: UIApplication.openSettingsURLString) else { return }
            opener.follow(.system(url))
        }
    }
    #endif
}

#if !targetEnvironment(macCatalyst)

/// The scan screen: RealityKit's `ObjectCaptureView` (the SwiftUI leaf in
/// `ObjectCaptureCanvas.swift`) under system buttons while capturing, then a
/// progress bar while the model is built. Cancel is always there.
@MainActor
final class ObjectScanViewController: UIViewController {
    private let folder: ObjectScanFolder
    private let onFinish: (ObjectScanModel.Outcome) -> Void
    /// Every outcome reaches `onFinish`, even once this screen is gone, so a
    /// built model is always attached or its folder removed.
    private lazy var model = ObjectScanModel(folder: folder) { [weak self, onFinish = self.onFinish] outcome in
        guard let self, presentingViewController != nil else {
            onFinish(outcome)
            return
        }
        // The scan dismisses itself and reports after, so the composer's
        // alert or attachment lands on the composer, not this screen.
        dismiss(animated: true) { onFinish(outcome) }
    }

    private var captureView: UIViewController?
    private var mountedCaptureID: ObjectIdentifier?
    private let cancelButton = UIButton(configuration: .glass())
    private let instructionLabel = UILabel()
    private let feedbackLabel = UILabel()
    private let primaryButton = UIButton(configuration: .prominentGlass())
    private let secondaryButton = UIButton(configuration: .glass())
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let progressLabel = UILabel()
    private let progressStack = UIStackView()

    init(folder: ObjectScanFolder, onFinish: @escaping (ObjectScanModel.Outcome) -> Void) {
        self.folder = folder
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark
        view.accessibilityIdentifier = "objectScan"

        cancelButton.configuration?.title = String(localized: "Cancel")
        cancelButton.accessibilityIdentifier = "objectScan.cancel"
        cancelButton.addAction(UIAction { [weak self] _ in self?.model.cancel() }, for: .primaryActionTriggered)

        primaryButton.accessibilityIdentifier = "objectScan.primary"
        primaryButton.addAction(UIAction { [weak self] _ in self?.primaryTapped() }, for: .primaryActionTriggered)
        secondaryButton.accessibilityIdentifier = "objectScan.secondary"
        secondaryButton.addAction(UIAction { [weak self] _ in self?.secondaryTapped() }, for: .primaryActionTriggered)

        for label in [instructionLabel, feedbackLabel, progressLabel] {
            label.textAlignment = .center
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
            label.textColor = .white
        }
        instructionLabel.font = .preferredFont(forTextStyle: .headline)
        feedbackLabel.font = .preferredFont(forTextStyle: .subheadline)
        feedbackLabel.textColor = .systemYellow
        progressLabel.font = .preferredFont(forTextStyle: .body)
        progressView.accessibilityIdentifier = "objectScan.progress"

        progressStack.axis = .vertical
        progressStack.spacing = 16
        progressStack.addArrangedSubview(progressLabel)
        progressStack.addArrangedSubview(progressView)

        let buttons = UIStackView(arrangedSubviews: [secondaryButton, primaryButton])
        buttons.axis = .horizontal
        buttons.spacing = 16
        let bottom = UIStackView(arrangedSubviews: [feedbackLabel, instructionLabel, buttons])
        bottom.axis = .vertical
        bottom.alignment = .center
        bottom.spacing = 12

        for subview in [cancelButton, bottom, progressStack] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            cancelButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
            cancelButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            bottom.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 20),
            bottom.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -20),
            bottom.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            bottom.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -16),
            progressStack.centerYAnchor.constraint(equalTo: guide.centerYAnchor),
            progressStack.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            progressStack.widthAnchor.constraint(equalTo: guide.widthAnchor, multiplier: 0.7),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // A scan and its reconstruction run while the screen stays on, as in
        // Apple's sample: a locked device suspends both.
        ScreenAwakeController.shared.setObjectScanActive(true)
        model.start()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        ScreenAwakeController.shared.setObjectScanActive(false)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Nothing is ever presented over this screen, so disappearing means it
        // is gone. A scan that has not ended (closed from outside, e.g. the
        // router dismissing the whole stack) is stopped, which removes its
        // folder; after a normal end this does nothing.
        model.cancel()
    }

    override func updateProperties() {
        super.updateProperties()
        mountCaptureView(for: model.captureID)
        cancelButton.isEnabled = !model.isCancelling && model.phase != .ended
        switch model.phase {
        case .capturing:
            progressStack.isHidden = true
            applyCapture(model.isCancelling ? nil : model.captureStep)
        case .reconstructing(let fraction):
            progressStack.isHidden = false
            applyCapture(nil)
            progressView.progress = Float(fraction)
            progressLabel.text = model.isCancelling
                ? String(localized: "Cancelling…")
                : String(localized: "Building 3D model… \(fraction.formatted(.percent.precision(.fractionLength(0))))\nKeep Oppi open until it's done.")
        case .ended:
            progressStack.isHidden = true
            applyCapture(nil)
        }
    }

    private func applyCapture(_ step: ObjectScanModel.CaptureStep?) {
        feedbackLabel.text = step == nil ? nil : model.feedbackMessage
        feedbackLabel.isHidden = feedbackLabel.text == nil
        secondaryButton.menu = step == .passComplete ? scanAnotherSideMenu : nil
        secondaryButton.showsMenuAsPrimaryAction = step == .passComplete
        switch step {
        case .ready:
            show(
                instruction: String(localized: "Point at the object, then tap Continue."),
                primary: String(localized: "Continue"),
                secondary: nil
            )
        case .detecting:
            show(
                instruction: String(localized: "Fit the box around the object, then start capturing."),
                primary: String(localized: "Start Capture"),
                secondary: String(localized: "Reset")
            )
        case .passComplete:
            show(
                instruction: String(localized: "Scan pass complete."),
                primary: String(localized: "Finish"),
                secondary: String(localized: "Scan Another Side")
            )
        case .capturing:
            show(instruction: String(localized: "Move slowly around the object."), primary: nil, secondary: nil)
        case .saving:
            show(instruction: String(localized: "Saving photos…"), primary: nil, secondary: nil)
        case .starting, nil:
            show(instruction: nil, primary: nil, secondary: nil)
        }
    }

    private var scanAnotherSideMenu: UIMenu {
        UIMenu(children: [
            UIAction(
                title: String(localized: "Flip Object"),
                subtitle: String(localized: "Turn it over to capture the bottom"),
                image: UIImage(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
            ) { [weak self] _ in self?.model.scanAnotherSide(flipped: true) },
            UIAction(
                title: String(localized: "Keep Orientation"),
                subtitle: String(localized: "Capture again from a lower angle"),
                image: UIImage(systemName: "camera.rotate")
            ) { [weak self] _ in self?.model.scanAnotherSide(flipped: false) },
        ])
    }

    private func show(instruction: String?, primary: String?, secondary: String?) {
        instructionLabel.text = instruction
        instructionLabel.isHidden = instruction == nil
        primaryButton.configuration?.title = primary
        primaryButton.isHidden = primary == nil
        secondaryButton.configuration?.title = secondary
        secondaryButton.isHidden = secondary == nil
    }

    private func primaryTapped() {
        if model.captureStep == .passComplete {
            model.finishCapture()
        } else {
            model.advance()
        }
    }

    /// Reset while detecting; after a pass the button opens its menu instead.
    private func secondaryTapped() {
        if model.captureStep == .detecting {
            model.resetDetection()
        }
    }

    /// Apple's capture view lives as long as the capture session does.
    private func mountCaptureView(for captureID: ObjectIdentifier?) {
        guard captureID != mountedCaptureID else { return }
        if let captureView {
            captureView.willMove(toParent: nil)
            captureView.view.removeFromSuperview()
            captureView.removeFromParent()
            self.captureView = nil
        }
        mountedCaptureID = captureID
        guard let host = model.makeCaptureView() else { return }
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(host.view, at: 0)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        captureView = host
    }
}

#endif
