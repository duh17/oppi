import UIKit

/// The sidebar's living π as the 3D scene the mark is a flat drawing of:
/// `pi-elves.usdz` in the app bundle, which
/// `clients/apple/scripts/pi-elves-gen.py` builds from `LivingPiPlanner`'s slots
/// and the icon's tints. The mark's long press opens it as a sheet over the
/// sidebar; Done closes it.
///
/// The scene is the app's own `USDZSceneView`, so nothing here plays it: the
/// model's animation loops on its own, pauses in the background, and stops
/// drawing when the sheet goes away.
final class LivingPiSceneViewController: UIViewController {
    /// The scene as it ships. Nil only when the resource is missing, and then the
    /// mark stays only a mark.
    static var bundledSceneURL: URL? {
        Bundle.main.url(forResource: "pi-elves", withExtension: "usdz")
    }

    /// Opens the scene as a sheet, unless another sheet is already up: the long
    /// press cannot stack two.
    static func present(from presenter: UIViewController) {
        guard presenter.presentedViewController == nil, let sceneURL = bundledSceneURL else { return }
        Telemetry.record(AppFeatureOpen(feature: .livingPi))
        let scene = LivingPiSceneViewController(
            sceneURL: sceneURL,
            palette: ThemeRuntimeState.currentPalette()
        )
        let navigation = UINavigationController(rootViewController: scene)
        navigation.overrideUserInterfaceStyle = ThemeRuntimeState.currentThemeID().preferredColorScheme == .light
            ? .light : .dark
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        presenter.present(navigation, animated: true)
    }

    private let sceneURL: URL
    private let palette: ThemePalette
    private let sceneView = USDZSceneView()

    private init(sceneURL: URL, palette: ThemePalette) {
        self.sceneURL = sceneURL
        self.palette = palette
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Living π")
        view.backgroundColor = palette.ui.bgDark
        let done = UIBarButtonItem(
            systemItem: .done,
            primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) }
        )
        done.accessibilityIdentifier = "workspace.appIcon.done"
        navigationItem.rightBarButtonItem = done

        // Orbiting is the point of a model, and the sways and hops read as depth
        // from the side as well as the front.
        sceneView.isInteractive = true
        sceneView.accessibilityIdentifier = "workspace.appIcon.scene"
        sceneView.accessibilityLabel = String(localized: "The living π with its elves at work")
        sceneView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sceneView)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            sceneView.topAnchor.constraint(equalTo: guide.topAnchor),
            sceneView.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            sceneView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            sceneView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
        ])
        sceneView.onLoadFailed = { [weak self] in self?.showUnavailable() }
        sceneView.show(fileURL: sceneURL)
    }

    /// RealityKit refused the model: say so where the scene would be, rather than
    /// leave the sheet an empty room behind its Done.
    private func showUnavailable() {
        sceneView.clear()
        sceneView.isHidden = true
        let message = UILabel()
        message.text = String(localized: "The 3D scene could not be loaded.")
        message.font = UIFont.preferredFont(forTextStyle: .callout)
        message.adjustsFontForContentSizeCategory = true
        message.textColor = palette.ui.comment
        message.textAlignment = .center
        message.numberOfLines = 0
        message.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(message)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            message.centerYAnchor.constraint(equalTo: guide.centerYAnchor),
            message.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24),
            message.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24),
        ])
    }
}
