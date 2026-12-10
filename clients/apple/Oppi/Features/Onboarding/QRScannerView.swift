import AVFoundation
import UIKit
// VisionKit's live scanner is unavailable to Mac Catalyst; the Mac build gets
// the type at the end of this file instead.
#if !targetEnvironment(macCatalyst)
import VisionKit

/// Scans a QR code with VisionKit and hands its text payload to the caller:
/// either an Oppi pairing invite (`init(onScan:)`) or any custom payload
/// (`init(identifierPrefix:availabilityOverride:unsupportedMessage:onPayload:)`),
/// such as a WireGuard `.conf`. Presented in a navigation sheet with Cancel.
///
/// When the device cannot scan (simulator or unsupported hardware) or camera
/// access was denied/restricted, the sheet shows a clear unavailable state
/// instead of a black screen.
@MainActor
final class QRScannerViewController: UIViewController, DataScannerViewControllerDelegate {
    enum ScanOutcome: Equatable {
        /// The payload was accepted; stop scanning.
        case accept
        /// Not a payload this scanner cares about; keep scanning silently.
        case ignore
        /// Not a usable payload; show a short error banner and keep scanning.
        case reject(String)
    }

    enum Availability: Equatable {
        case available
        case needsPermission
        case cameraDenied(canOpenSettings: Bool)
        case unsupported
    }

    /// The scanner needs a camera and on-device recognition (not the simulator).
    static var isAvailable: Bool {
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }

    /// True when the device hardware supports VisionKit live scanning (false on
    /// Simulator and unsupported hardware). Stays true when camera access is
    /// denied so callers can still present the camera-denied recovery state.
    static var isSupported: Bool {
        DataScannerViewController.isSupported
    }

    private let identifierPrefix: String
    private let availabilityOverride: Availability?
    private let unsupportedMessage: String
    private let onPayload: (QRScannerViewController, String) -> ScanOutcome
    private var scanner: DataScannerViewController?
    private var didScan = false
    private var isRequestingPermission = false
    private var lastRejectedPayload: String?
    private var errorDismissTask: Task<Void, Never>?

    private let errorBanner = UIView()
    private let errorLabel = UILabel()

    /// Scans an Oppi pairing QR code (signed or unsigned v3 invite payload, or
    /// invite URL). Other QR codes are ignored and scanning continues.
    convenience init(onScan: @escaping (QRScannerViewController, ServerCredentials) -> Void) {
        self.init(
            identifierPrefix: "onboarding.qrScanner",
            unsupportedMessage: String(localized: "This \(UIDevice.current.model) can\u{2019}t scan QR codes here. Enter the pairing code or link manually instead.")
        ) { controller, payload in
            guard let credentials = ServerCredentials.decodeInvitePayload(payload)
                ?? ServerCredentials.decodeInviteURLString(payload) else {
                return .ignore
            }
            onScan(controller, credentials)
            return .accept
        }
    }

    init(
        identifierPrefix: String = "onboarding.qrScanner",
        availabilityOverride: Availability? = nil,
        unsupportedMessage: String? = nil,
        onPayload: @escaping (QRScannerViewController, String) -> ScanOutcome
    ) {
        self.identifierPrefix = identifierPrefix
        self.availabilityOverride = availabilityOverride
        self.unsupportedMessage = unsupportedMessage
            ?? String(localized: "This \(UIDevice.current.model) can\u{2019}t scan QR codes here.")
        self.onPayload = onPayload
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Scan QR Code")
        let cancel = UIBarButtonItem(
            systemItem: .cancel,
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                Router.finish(self)
            }
        )
        cancel.accessibilityIdentifier = "\(identifierPrefix).cancel"
        navigationItem.leftBarButtonItem = cancel
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        errorDismissTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildErrorBanner()
        applyAvailability(resolveAvailability())
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let availability = resolveAvailability()
        applyAvailability(availability)
        switch availability {
        case .available:
            startLiveScanner()
        case .needsPermission:
            requestCameraPermission()
        case .cameraDenied, .unsupported:
            break
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        scanner?.stopScanning()
        errorDismissTask?.cancel()
    }

    /// Processes a decoded QR payload string. Exposed for unit tests to verify
    /// accepted, ignored, and rejected payload handling without a live camera.
    @discardableResult
    func handleScannedPayload(_ payload: String) -> ScanOutcome {
        guard !didScan else { return .ignore }
        let outcome = onPayload(self, payload)
        switch outcome {
        case .accept:
            didScan = true
            lastRejectedPayload = nil
            hideErrorBanner()
            scanner?.stopScanning()
        case .ignore:
            break
        case .reject(let message):
            if lastRejectedPayload != payload || errorBanner.isHidden {
                lastRejectedPayload = payload
                showErrorBanner(message)
            }
        }
        return outcome
    }

    // MARK: - Availability

    private func resolveAvailability() -> Availability {
        if let availabilityOverride { return availabilityOverride }
        guard DataScannerViewController.isSupported else { return .unsupported }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return DataScannerViewController.isAvailable ? .available : .unsupported
        case .notDetermined:
            return .needsPermission
        case .denied:
            return .cameraDenied(canOpenSettings: true)
        case .restricted:
            return .cameraDenied(canOpenSettings: false)
        @unknown default:
            return .unsupported
        }
    }

    private func requestCameraPermission() {
        guard !isRequestingPermission else { return }
        isRequestingPermission = true
        Task { [weak self] in
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard let self else { return }
            self.isRequestingPermission = false
            guard self.view.window != nil else { return }
            if granted, DataScannerViewController.isSupported, DataScannerViewController.isAvailable {
                self.applyAvailability(.available)
                self.startLiveScanner()
            } else {
                self.applyAvailability(self.resolveAvailability())
            }
        }
    }

    private func applyAvailability(_ availability: Availability) {
        let palette = ThemeRuntimeState.currentPalette()
        switch availability {
        case .available:
            contentUnavailableConfiguration = nil
            view.backgroundColor = .black
            mountScannerIfNeeded()
        case .needsPermission:
            contentUnavailableConfiguration = nil
            view.backgroundColor = .black
        case .cameraDenied(let canOpenSettings):
            unmountScannerIfNeeded()
            view.backgroundColor = palette.ui.bg
            var config = UIContentUnavailableConfiguration.loadState(
                .empty(
                    title: String(localized: "Camera Access Needed"),
                    systemImage: "camera.fill",
                    message: String(localized: "Allow camera access in Settings to scan a QR code.")
                ),
                palette: palette,
                background: palette.ui.bg
            )
            if canOpenSettings {
                config.setProminentButton(String(localized: "Open Settings")) { [weak self] in
                    guard let self, let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    AppRootEnvironment.near(self)?.opener.follow(.system(url))
                }
            }
            contentUnavailableConfiguration = config
            view.accessibilityIdentifier = "\(identifierPrefix).unavailable"
        case .unsupported:
            unmountScannerIfNeeded()
            view.backgroundColor = palette.ui.bg
            contentUnavailableConfiguration = UIContentUnavailableConfiguration.loadState(
                .empty(
                    title: String(localized: "Camera Unavailable"),
                    systemImage: "qrcode.viewfinder",
                    message: unsupportedMessage
                ),
                palette: palette,
                background: palette.ui.bg
            )
            view.accessibilityIdentifier = "\(identifierPrefix).unavailable"
        }
    }

    private func mountScannerIfNeeded() {
        guard scanner == nil else { return }
        let live = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        live.delegate = self
        addChild(live)
        live.view.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(live.view, belowSubview: errorBanner)
        NSLayoutConstraint.activate([
            live.view.topAnchor.constraint(equalTo: view.topAnchor),
            live.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            live.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            live.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        live.didMove(toParent: self)
        scanner = live
    }

    private func unmountScannerIfNeeded() {
        guard let scanner else { return }
        scanner.stopScanning()
        scanner.willMove(toParent: nil)
        scanner.view.removeFromSuperview()
        scanner.removeFromParent()
        self.scanner = nil
    }

    private func startLiveScanner() {
        guard !didScan, let scanner, !scanner.isScanning else { return }
        try? scanner.startScanning()
    }

    // MARK: - Error banner

    private func buildErrorBanner() {
        errorBanner.translatesAutoresizingMaskIntoConstraints = false
        errorBanner.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        errorBanner.layer.cornerRadius = 14
        errorBanner.layer.cornerCurve = .continuous
        errorBanner.isHidden = true
        errorBanner.accessibilityIdentifier = "\(identifierPrefix).error"

        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.font = .scaled(.subheadline, .medium)
        errorLabel.textColor = .white
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.adjustsFontForContentSizeCategory = true

        errorBanner.addSubview(errorLabel)
        view.addSubview(errorBanner)
        NSLayoutConstraint.activate([
            errorLabel.topAnchor.constraint(equalTo: errorBanner.topAnchor, constant: 10),
            errorLabel.bottomAnchor.constraint(equalTo: errorBanner.bottomAnchor, constant: -10),
            errorLabel.leadingAnchor.constraint(equalTo: errorBanner.leadingAnchor, constant: 16),
            errorLabel.trailingAnchor.constraint(equalTo: errorBanner.trailingAnchor, constant: -16),
            errorBanner.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            errorBanner.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            errorBanner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorBanner.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
        ])
    }

    private func showErrorBanner(_ message: String) {
        errorLabel.text = message
        errorBanner.accessibilityLabel = message
        errorBanner.isHidden = false
        UIAccessibility.post(notification: .announcement, argument: message)
        errorDismissTask?.cancel()
        errorDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, let self else { return }
            self.hideErrorBanner()
            self.lastRejectedPayload = nil
        }
    }

    private func hideErrorBanner() {
        errorDismissTask?.cancel()
        errorDismissTask = nil
        errorBanner.isHidden = true
    }

    // MARK: - DataScannerViewControllerDelegate

    func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
        handle(item)
    }

    func dataScanner(
        _ dataScanner: DataScannerViewController,
        didAdd addedItems: [RecognizedItem],
        allItems: [RecognizedItem]
    ) {
        // The first QR code found is accepted without a tap.
        if let first = addedItems.first {
            handle(first)
        }
    }

    private func handle(_ item: RecognizedItem) {
        guard case .barcode(let barcode) = item,
              let payload = barcode.payloadStringValue else {
            return
        }
        handleScannedPayload(payload)
    }
}
#else
/// The Mac has no live scanner: `isAvailable` is false, so onboarding never
/// offers Scan, and the Mac pairs by `oppi://` link or by hand.
@MainActor
final class QRScannerViewController: UIViewController {
    enum ScanOutcome: Equatable {
        case accept
        case ignore
        case reject(String)
    }

    enum Availability: Equatable {
        case available
        case needsPermission
        case cameraDenied(canOpenSettings: Bool)
        case unsupported
    }

    static var isAvailable: Bool { false }
    static var isSupported: Bool { false }

    convenience init(onScan: @escaping (QRScannerViewController, ServerCredentials) -> Void) {
        self.init { _, _ in .ignore }
    }

    init(
        identifierPrefix: String = "onboarding.qrScanner",
        availabilityOverride: Availability? = nil,
        unsupportedMessage: String? = nil,
        onPayload: @escaping (QRScannerViewController, String) -> ScanOutcome
    ) {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @discardableResult
    func handleScannedPayload(_ payload: String) -> ScanOutcome { .ignore }
}
#endif
