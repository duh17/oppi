import UIKit

typealias MarkdownAudioMediaSourceProvider = (
    _ embed: MarkdownAudioEmbed
) async throws -> AuthenticatedMediaSource

/// Playback identity for markdown embeds and file-browser audio. Same relative
/// path in different workspace/session/worktree scopes must not share an item ID.
enum AudioPlaybackItemID {
    static func markdown(embed: MarkdownAudioEmbed, worktreeID: String?) -> String {
        scoped(
            prefix: "markdown-audio",
            kind: embed.reference.kind.rawValue,
            serverID: embed.reference.sourceServerID,
            workspaceID: embed.reference.workspaceID,
            sessionID: embed.reference.sourceSessionID,
            worktreeID: worktreeID,
            path: embed.filePath
        )
    }

    static func fileBrowser(
        path: String,
        workspaceID: String,
        sessionID: String?,
        worktreeID: String?
    ) -> String {
        scoped(
            prefix: "file-audio",
            kind: "workspaceFile",
            serverID: nil,
            workspaceID: workspaceID,
            sessionID: sessionID,
            worktreeID: worktreeID,
            path: path
        )
    }

    static func scoped(
        prefix: String,
        kind: String,
        serverID: String?,
        workspaceID: String?,
        sessionID: String?,
        worktreeID: String?,
        path: String
    ) -> String {
        [prefix, kind, serverID ?? "", workspaceID ?? "", sessionID ?? "", worktreeID ?? "", path]
            .joined(separator: "|")
    }
}

enum MarkdownInlineAudioLayout {
    static let autoplay = false
    /// The voice message strip.
    static let compactHeight: CGFloat = 64

    /// A file embed's card, with its cover.
    static func reservedHeight(forWidth width: CGFloat) -> CGFloat {
        _ = width
        return NativeAudioTrackCardView.height
    }
}

/// Native player host for Oppi wiki-file audio embeds: the track card.
///
/// Playback stays user-initiated. Source resolution uses the same authenticated
/// range routes as inline video; the file's headers name it and say whether it
/// has a cover, and its waveform is decoded once per file version. Expand
/// presents the lyrics-first full-screen player.
@MainActor
final class NativeMarkdownAudioView: UIView {
    private let card = NativeAudioTrackCardView()
    private var heightConstraint: NSLayoutConstraint?
    private var currentEmbed: MarkdownAudioEmbed?
    private var currentIdentity: String?
    private var currentSource: AuthenticatedMediaSource?
    /// The server's read of the file's headers, so the idle card can name the
    /// clip from its tags, show its length, and fetch its cover.
    private var mediaInfo: MediaInfo?
    /// The headers were asked for and answered or failed: the cover can be
    /// decided (embedded or drawn) instead of the placeholder.
    private var mediaInfoSettled = false
    private var levels: [Float]?
    private var resolutionTask: Task<Void, Never>?
    /// The full-size waveform read a first play asks for.
    private var levelsTask: Task<Void, Never>?
    private var sourceProvider: MarkdownAudioMediaSourceProvider?
    private var audioPlayer: AudioPlayerService?
    private var renderingMode: ContentRenderingMode = .live
    private(set) var reservedHeight: CGFloat = MarkdownInlineAudioLayout.reservedHeight(forWidth: .nan)
    private var isUnavailable = false
    private var worktreeID: String?
    private var sidecarProvider: TimedTextSidecarProvider?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        resolutionTask?.cancel()
        levelsTask?.cancel()
    }

    func prepareForRemoval() {
        resolutionTask?.cancel()
        resolutionTask = nil
        levelsTask?.cancel()
        levelsTask = nil
        currentIdentity = nil
        currentSource = nil
    }

    func apply(
        embed: MarkdownAudioEmbed,
        sourceProvider: MarkdownAudioMediaSourceProvider?,
        audioPlayer: AudioPlayerService?,
        renderingMode: ContentRenderingMode,
        preferredDisplayWidth: CGFloat?,
        worktreeID: String? = nil,
        sidecarProvider: TimedTextSidecarProvider? = nil
    ) {
        let width = preferredDisplayWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            ?? (bounds.width > 0 ? bounds.width : 320)
        let identity = [
            embed.reference.target,
            embed.reference.fileCandidatePath ?? "",
            embed.reference.workspaceID ?? "",
            embed.reference.sourceSessionID ?? "",
            worktreeID ?? "",
            String(describing: renderingMode),
        ].joined(separator: "|")
        let nextHeight = MarkdownInlineAudioLayout.reservedHeight(forWidth: width)
        applyReservedHeight(nextHeight)

        if identity == currentIdentity {
            refreshCard()
            return
        }

        currentIdentity = identity
        currentEmbed = embed
        self.renderingMode = renderingMode
        self.sourceProvider = sourceProvider
        self.audioPlayer = audioPlayer
        self.worktreeID = worktreeID
        self.sidecarProvider = sidecarProvider
        currentSource = nil
        mediaInfo = nil
        mediaInfoSettled = renderingMode == .export
        levels = nil
        isUnavailable = false
        resolutionTask?.cancel()
        levelsTask?.cancel()
        refreshCard()

        if renderingMode == .export { return }

        guard let sourceProvider else {
            showUnavailable()
            return
        }

        resolutionTask = Task { [weak self] in
            do {
                let source = try await sourceProvider(embed)
                guard let self, !Task.isCancelled, self.currentIdentity == identity else { return }
                self.currentSource = source
                self.isUnavailable = false
                self.levels = AudioWaveformStore.shared.cachedLevels(for: source)
                self.refreshCard()
                // Missing headers leave the file name, a blank length and the
                // drawn cover; playback still works.
                let info = try? await source.loadMediaInfo()
                guard !Task.isCancelled, self.currentIdentity == identity else { return }
                self.mediaInfo = info
                self.mediaInfoSettled = true
                self.refreshCard()
                self.audioPlayer?.setNowPlayingTrack(self.nowPlayingTrack(for: embed), for: self.playbackItemID(for: embed))
                await self.loadLevels(source: source, identity: identity, upTo: AudioWaveformStore.eagerBytes)
            } catch {
                guard let self, !Task.isCancelled, self.currentIdentity == identity else { return }
                self.showUnavailable()
            }
        }
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        let heightConstraint = heightAnchor.constraint(
            equalToConstant: MarkdownInlineAudioLayout.reservedHeight(forWidth: .nan)
        )
        self.heightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            heightConstraint,
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func applyReservedHeight(_ height: CGFloat) {
        reservedHeight = height
        heightConstraint?.constant = height
    }

    private func playbackItemID(for embed: MarkdownAudioEmbed) -> String {
        AudioPlaybackItemID.markdown(embed: embed, worktreeID: worktreeID)
    }

    /// The tags' title, artist and album once the headers are read, else the file name.
    private func trackLabel(for embed: MarkdownAudioEmbed) -> AudioTrackLabel {
        AudioTrackLabel(fileName: (embed.filePath as NSString).lastPathComponent, info: mediaInfo)
    }

    /// The cover to show: nil (placeholder) until the headers are settled.
    private func artworkRequest(for embed: MarkdownAudioEmbed) -> AudioArtworkRequest? {
        guard mediaInfoSettled else { return nil }
        return AudioArtworkRequest(label: trackLabel(for: embed), info: mediaInfo, source: currentSource)
    }

    private func nowPlayingTrack(for embed: MarkdownAudioEmbed) -> NowPlayingTrack {
        NowPlayingTrack(label: trackLabel(for: embed), info: mediaInfo, artwork: artworkRequest(for: embed))
    }

    private func refreshCard() {
        guard let embed = currentEmbed else { return }
        let live = renderingMode != .export
        card.apply(NativeAudioTrackCardView.Content(
            itemID: playbackItemID(for: embed),
            label: trackLabel(for: embed),
            artwork: artworkRequest(for: embed),
            durationSeconds: mediaInfo?.durationSeconds,
            levels: levels,
            audioPlayer: live ? audioPlayer : nil,
            isUnavailable: isUnavailable,
            onPlay: { [weak self] in self?.togglePlayback() },
            onExpand: { [weak self] in self?.expand() },
            onSeek: { [weak self] time in self?.audioPlayer?.seek(to: time) }
        ))
    }

    /// A played clip is worth its whole download: ask again with the full limit.
    private func loadLevels(source: AuthenticatedMediaSource, identity: String, upTo limit: Int64) async {
        guard levels == nil else { return }
        let loaded = await AudioWaveformStore.shared.levels(for: source, upTo: limit)
        guard !Task.isCancelled, currentIdentity == identity, let loaded else { return }
        levels = loaded
        refreshCard()
    }

    private func showUnavailable() {
        isUnavailable = true
        currentSource = nil
        refreshCard()
    }

    private func togglePlayback() {
        guard renderingMode != .export else { return }
        guard let embed = currentEmbed, let audioPlayer else { return }
        let itemID = playbackItemID(for: embed)
        if audioPlayer.loadingItemID == itemID {
            audioPlayer.stop()
            refreshCard()
            return
        }
        if audioPlayer.playingItemID == itemID {
            if audioPlayer.isPaused {
                audioPlayer.resume()
            } else {
                audioPlayer.pause()
            }
            refreshCard()
            return
        }
        guard let source = currentSource else {
            showUnavailable()
            return
        }
        audioPlayer.toggleMediaPlayback(
            source: source,
            itemID: itemID,
            track: nowPlayingTrack(for: embed),
            timedTextLoader: makeTimedTextLoader(for: embed)
        )
        refreshCard()
        if levels == nil, let identity = currentIdentity {
            levelsTask?.cancel()
            levelsTask = Task { [weak self] in
                await self?.loadLevels(source: source, identity: identity, upTo: AudioWaveformStore.maximumBytes)
            }
        }
    }

    private func expand() {
        guard let embed = currentEmbed else { return }
        if isUnavailable {
            openResourceReference(embed.reference)
            return
        }
        let title = (embed.filePath as NSString).lastPathComponent
        let itemID = playbackItemID(for: embed)
        let presentedTimedText = timedTextForPresentation(itemID: itemID)
        let loader = makeTimedTextLoader(for: embed)
        let shareSource = currentSource
        let shareSourceProvider = sourceProvider
        let shareFileData: (() async throws -> Data)?
        if shareSource != nil || shareSourceProvider != nil {
            shareFileData = {
                let source: AuthenticatedMediaSource
                if let shareSource {
                    source = shareSource
                } else if let shareSourceProvider {
                    source = try await shareSourceProvider(embed)
                } else {
                    throw CocoaError(.fileNoSuchFile)
                }
                return try await source.loadFileData()
            }
        } else {
            shareFileData = nil
        }
        AudioLyricsPlayerPresenter.present(
            from: self,
            title: title,
            trackLabel: trackLabel(for: embed),
            artwork: artworkRequest(for: embed),
            lyrics: nil,
            itemID: itemID,
            audioPlayer: audioPlayer,
            play: { [weak self] timedText in
                self?.ensurePlaying(timedText: timedText)
            },
            openFile: { [weak self] in
                guard let self, let reference = self.currentEmbed?.reference else { return }
                self.openResourceReference(reference)
            },
            shareFileData: shareFileData,
            autoplayOnAppear: false,
            timedText: presentedTimedText,
            sidecarLoader: presentedTimedText == nil ? loader : nil
        )
    }

    private func openResourceReference(_ reference: ResourceReference) {
        AppRootEnvironment.near(self)?.opener.follow(.resourceReference(reference))
    }

    private func ensurePlaying(timedText: TimedText.LoadResult?) {
        guard let embed = currentEmbed, let audioPlayer else { return }
        let itemID = playbackItemID(for: embed)
        if audioPlayer.playingItemID == itemID {
            if audioPlayer.isPaused { audioPlayer.resume() }
            return
        }
        guard let source = currentSource else { return }
        audioPlayer.toggleMediaPlayback(
            source: source,
            itemID: itemID,
            track: nowPlayingTrack(for: embed),
            timedText: timedText ?? .empty,
            timedTextLoader: makeTimedTextLoader(for: embed)
        )
    }

    private func timedTextForPresentation(itemID: String) -> TimedText.LoadResult? {
        guard let audioPlayer,
              audioPlayer.playingItemID == itemID || audioPlayer.loadingItemID == itemID,
              !audioPlayer.nowPlayingTimedText.tracks.isEmpty else {
            return nil
        }
        return audioPlayer.nowPlayingTimedText
    }

    private func makeTimedTextLoader(
        for embed: MarkdownAudioEmbed
    ) -> (() async -> TimedText.LoadResult)? {
        guard let sidecarProvider else { return nil }
        let filePath = embed.filePath
        let reference = embed.reference
        return {
            await sidecarProvider(filePath, .audio, reference)
        }
    }
}
