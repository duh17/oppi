import Foundation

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
}
