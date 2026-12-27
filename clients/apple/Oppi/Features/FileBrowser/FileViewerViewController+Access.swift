import UIKit

extension FileViewerViewController {
    /// Reads the file and what its reader shows: a workspace's file with the folder the workspace is mounted at.
    var fileAccess: FileViewerFileAccess {
        var access = configuration.fileAccess
        if configuration.source == .workspaceFile, configuration.worktreeId == nil {
            access.hostMount = services.hostMount(configuration.workspaceId)
        }
        return access
    }

    /// Reader content with the file's origin, for relative images, media,
    /// 3D scenes, HTML sibling assets, and captions.
    func fullScreenContent(text: String) -> FullScreenCodeContent {
        fileAccess.fullScreenContent(
            text: text,
            sourcePath: loadedHostFilePath ?? currentFilePath,
            pagePath: currentFilePath,
            api: loadedApiClient ?? services.apiClient(),
            audioPlayer: services.audioPlayer
        )
    }

    /// The connection's client arriving after a load that found none: load the
    /// file again with it. Reading `services.apiClient()` here is also what
    /// makes the client arriving re-run the pass that calls this.
    func reloadAfterMissingClient() {
        guard services.apiClient() != nil, loadFailedWithoutClient, isOnScreen else { return }
        startLoad()
    }

    var addToChatDestination: ComposerCanvasDestination? { configuration.addToChatDestination }
    var showsPictureCard: Bool { configuration.showsPictureCard }

    var shownPicture: (any FileRenderer)? {
        if !showsPictureCard, case .rendered(let renderer, _) = content, renderer.isPicture { renderer } else { nil }
    }

    private var isStackRoot: Bool {
        guard let navigationController else { return true }
        return navigationController.viewControllers.first === stackScreen
    }

    /// A picture's own screen closes by a swipe down too, when it lies over another screen. Beside something it stays.
    func installDownSwipe(on view: UIView) {
        guard configuration.chromeMode == .pushed, !configuration.isPaneRoot,
              configuration.allowsHorizontalBackSwipe, !isStackRoot else { return }
        let installer = HorizontalBackSwipeGestureInstaller(onBack: { [weak self] in
            guard let self, presentingViewController == nil, !isStackRoot else { return }
            navigateBack()
        }, direction: .down)
        installer.install(on: view)
        mountedDownSwipe = installer
    }
}
