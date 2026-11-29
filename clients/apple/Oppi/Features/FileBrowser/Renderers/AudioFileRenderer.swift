import UIKit

/// A range-streamed audio file in the lyrics player, with timed text beside
/// the file. The file downloads only when the person shares it.
final class AudioFileRenderer: FileRenderer {
    private let source: AuthenticatedMediaSource
    private let file: FileRenderInput
    private var timedText = TimedText.LoadResult.empty {
        didSet { host?.setNeedsUpdateProperties() }
    }
    private var timedTextLoadFinished = false
    /// The server's read of the headers: the tags name the clip under the
    /// viewer's file-name title, and the format sits under the seek bar.
    private var mediaInfo: MediaInfo? {
        didSet { host?.setNeedsUpdateProperties() }
    }
    /// The headers were asked for: the cover is decided (embedded or drawn).
    private var mediaInfoSettled = false
    private weak var host: FileRendererHost?
    private var player: AudioLyricsPlayerViewController?

    private init(source: AuthenticatedMediaSource, file: FileRenderInput) {
        self.source = source
        self.file = file
    }

    static func load(_ file: FileRenderInput) async throws -> AudioFileRenderer? {
        let source = try await file.access.mediaSource(
            api: file.api,
            path: file.path,
            contentTypeHint: MediaMimeType.audioMimeType(forPathExtension: file.fileExtension),
            sourceFileExtension: file.fileExtension
        )
        guard file.isCurrent() else { return nil }
        return AudioFileRenderer(source: source, file: file)
    }

    static var retention: FileRendererRetention { .keepOnReshow }

    func finishLoading() async {
        // Missing headers leave the player as it is: playback does not need them.
        async let info = try? source.loadMediaInfo()
        let result = await file.access.loadTimedText(api: file.api, path: file.path, kind: .audio)
        let loadedInfo = await info
        guard file.isCurrent() else { return }
        timedTextLoadFinished = true
        timedText = result
        mediaInfoSettled = true
        mediaInfo = loadedInfo
    }

    func mount(in host: FileRendererHost) -> UIView {
        self.host = host
        let player = AudioLyricsPlayerViewController(configuration: configuration())
        let page = UIView()
        host.addPage(page)
        host.mountChild(player) {
            player.view.translatesAutoresizingMaskIntoConstraints = false
            page.addSubview(player.view)
            let safe = page.safeAreaLayoutGuide
            NSLayoutConstraint.activate([
                player.view.topAnchor.constraint(equalTo: safe.topAnchor),
                player.view.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
                player.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
                player.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            ])
        }
        self.player = player
        return page
    }

    /// The lyrics follow what plays: the viewer calls this from `updateProperties()`.
    func updateMounted(palette: ThemePalette) {
        player?.apply(configuration())
    }

    private var itemID: String {
        AudioPlaybackItemID.fileBrowser(
            path: file.path,
            workspaceID: file.access.workspaceId,
            sessionID: file.access.sessionId,
            worktreeID: file.access.worktreeId
        )
    }

    /// Reads the player's `@Observable` state.
    private func configuration() -> AudioLyricsPlayerViewController.Configuration {
        let itemID = itemID
        let source = source
        let audioPlayer = file.audioPlayer
        let nowPlayingTimedText = audioPlayer?.nowPlayingTimedText
        let playbackTimedText =
            (audioPlayer?.playingItemID == itemID || audioPlayer?.loadingItemID == itemID)
            && !(nowPlayingTimedText?.tracks.isEmpty ?? true)
            ? (nowPlayingTimedText ?? timedText)
            : timedText
        let playbackTimedTextLoader = timedTextLoadFinished ? nil : file.timedTextLoader(kind: .audio)
        let label = AudioTrackLabel(fileName: file.fileName, info: mediaInfo)
        let artwork = mediaInfoSettled ? AudioArtworkRequest(label: label, info: mediaInfo, source: source) : nil
        let track = NowPlayingTrack(label: label, info: mediaInfo, artwork: artwork)
        return AudioLyricsPlayerViewController.Configuration(
            title: file.fileName,
            trackLabel: mediaInfo.map { AudioTrackLabel(fileName: file.fileName, info: $0) },
            artwork: artwork,
            lyrics: nil,
            itemID: itemID,
            audioPlayer: audioPlayer,
            play: { selectedTimedText in
                audioPlayer?.toggleMediaPlayback(
                    source: source,
                    itemID: itemID,
                    track: track,
                    timedText: selectedTimedText ?? playbackTimedText,
                    timedTextLoader: playbackTimedTextLoader
                )
            },
            openFile: nil,
            shareFileData: nil,
            autoplayOnAppear: false,
            showsCloseButton: false,
            usesNavigationBackButton: false,
            // The file viewer already owns the filename in navigation chrome.
            titlePresentation: .hostOwnsTitle,
            timedText: playbackTimedText,
            sidecarLoader: nil,
            dismiss: { [weak host] in host?.navigateBack() }
        )
    }

    /// Media stays range-streamed until the person asks to share the file.
    var share: ShareableFile { .remote(file.remoteShare) }
}
