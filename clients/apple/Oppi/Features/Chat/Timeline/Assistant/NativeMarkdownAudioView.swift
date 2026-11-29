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

    /// A data source's track: the server, the source, and the parameters it is read with (the
    /// path's own, then each default the path does not set). Its name is its identity, so the
    /// card in a reply, the card on a page and the now-playing pill are one item wherever the
    /// document is.
    static func dataSource(serverID: String?, path: LiveDocumentSourcePath, defaults: [String: String]) -> String {
        let own = Set(path.params.map(\.name))
        let parameters = path.params.map { "\($0.name)=\($0.value)" }
            + defaults.filter { !own.contains($0.key) }.map { "\($0.key)=\($0.value)" }
        return ["source-audio", serverID ?? "", path.name, parameters.sorted().joined(separator: "&")]
            .joined(separator: "|")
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
///
/// A `datasource:` track (`![Jazz](datasource:radio/now.audio)`) is the same card
/// over a plugin's audio source. Its read runs plugin code, so it waits for a
/// tap: until the document's live data is loaded, or the card's own play is
/// tapped, the card shows only the label the document wrote, and asks nothing.
/// Then it reads the track's label (the answer's words over the file's tags), and
/// a refusal shows in the server's words in place of its controls.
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
    /// The words in place of the controls, for a source's refusal; nil says "Audio unavailable".
    private var unavailableReason: String?
    /// The embed's path is a `datasource:` one: never a file, even when it names no source.
    private var isSourceTrack = false
    /// The source's track it names; nil for a file, and for a path outside the grammar.
    private var trackPath: LiveDocumentSourcePath?
    private var makeSourceTrack: MarkdownResourceAccess.MakeSourceTrack?
    private var sourceDefaults: [String: String] = [:]
    /// A source's read (its address, then its label) is running.
    private var isReadingTrack = false
    /// Play was tapped during or before that read: it starts once the label stands.
    private var playsWhenRead = false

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

    /// `makeSourceTrack` and `liveData` serve a `datasource:` track only: the document's
    /// provider for its server, and whether (and with which control values) its live data
    /// is loaded.
    func apply(
        embed: MarkdownAudioEmbed,
        sourceProvider: MarkdownAudioMediaSourceProvider?,
        audioPlayer: AudioPlayerService?,
        renderingMode: ContentRenderingMode,
        preferredDisplayWidth: CGFloat?,
        worktreeID: String? = nil,
        sidecarProvider: TimedTextSidecarProvider? = nil,
        makeSourceTrack: MarkdownResourceAccess.MakeSourceTrack? = nil,
        liveData: LiveDocumentReads = .notLoaded
    ) {
        let width = preferredDisplayWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            ?? (bounds.width > 0 ? bounds.width : 320)
        let sourceTrack = embed.sourceTrack
        let trackPath = try? sourceTrack?.get()
        let defaults = liveData.sourceDefaults
        let identity = [
            embed.reference.target,
            embed.reference.fileCandidatePath ?? "",
            embed.reference.workspaceID ?? "",
            embed.reference.sourceSessionID ?? "",
            worktreeID ?? "",
            String(describing: renderingMode),
            // A track is another read when its parameters change, and is read once loaded.
            trackPath.map { AudioPlaybackItemID.dataSource(serverID: nil, path: $0, defaults: defaults) } ?? "",
            trackPath != nil && liveData.defaults != nil ? "loaded" : "",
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
        isSourceTrack = sourceTrack != nil
        self.trackPath = trackPath
        self.makeSourceTrack = makeSourceTrack
        sourceDefaults = defaults
        isReadingTrack = false
        playsWhenRead = false
        currentSource = nil
        mediaInfo = nil
        mediaInfoSettled = renderingMode == .export
        levels = nil
        isUnavailable = false
        unavailableReason = nil
        resolutionTask?.cancel()
        levelsTask?.cancel()
        refreshCard()

        if case .failure(let problem) = sourceTrack {
            // The grammar's words: a path outside it names nothing, and is never read as a file.
            showUnavailable(reason: problem.reason.replacingOccurrences(of: "`", with: ""))
            return
        }

        if renderingMode == .export { return }

        if let trackPath {
            guard makeSourceTrack != nil else {
                showUnavailable(reason: "\(trackPath.name) is not reachable from here")
                return
            }
            // The track plays (or is paused) already, from this card before it was remounted or
            // from another: it shows what was read for it, the same as the pill, and asks nothing.
            let itemID = playbackItemID(for: embed)
            if let audioPlayer, audioPlayer.playingItemID == itemID || audioPlayer.loadingItemID == itemID,
               let read = Self.readTracks[itemID] {
                showRead(source: read.source, info: read.info)
                return
            }
            // Nothing is read until the person asks: Load live data, or this card's play.
            if liveData.defaults != nil { resolveTrack(thenPlay: false) }
            return
        }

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
        if let trackPath {
            return AudioPlaybackItemID.dataSource(
                serverID: embed.reference.sourceServerID, path: trackPath, defaults: sourceDefaults
            )
        }
        return AudioPlaybackItemID.markdown(embed: embed, worktreeID: worktreeID)
    }

    /// The tags' title, artist and album once the headers are read, else the file name. A
    /// source's track: its label's (the answer's words over the file's tags), else the label
    /// the document wrote, else the source's name; never a server path.
    private func trackLabel(for embed: MarkdownAudioEmbed) -> AudioTrackLabel {
        if isSourceTrack {
            return AudioTrackLabel(fileName: embed.writtenLabel ?? trackPath?.name ?? embed.filePath, info: mediaInfo)
        }
        return AudioTrackLabel(fileName: (embed.filePath as NSString).lastPathComponent, info: mediaInfo)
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
            unavailableReason: unavailableReason,
            isPreparing: isReadingTrack && playsWhenRead,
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

    private func showUnavailable(reason: String? = nil) {
        isUnavailable = true
        unavailableReason = reason
        currentSource = nil
        refreshCard()
    }

    /// Reads a source's track: its address with the document's defaults, then its label. A
    /// refusal (the read's own words, or an older server's) shows in place of the controls;
    /// `thenPlay` starts it once its label stands, so a refused read never reaches the player.
    /// One read at a time: a tap while one runs (the card shows it loading, up to the source's
    /// time limit) only asks it to play when it is done.
    private func resolveTrack(thenPlay: Bool) {
        guard let embed = currentEmbed, let trackPath, let makeSourceTrack else { return }
        if thenPlay { playsWhenRead = true }
        guard !isReadingTrack else {
            refreshCard()
            return
        }
        isReadingTrack = true
        refreshCard()
        let identity = currentIdentity
        let defaults = sourceDefaults
        resolutionTask?.cancel()
        resolutionTask = Task { [weak self] in
            do {
                let source = try await makeSourceTrack(trackPath, defaults)
                let info = try await source.loadSourceTrackLabel()
                guard let self, !Task.isCancelled, self.currentIdentity == identity else { return }
                let play = self.playsWhenRead
                self.isReadingTrack = false
                self.playsWhenRead = false
                Self.remember(self.playbackItemID(for: embed), source: source, info: info)
                self.showRead(source: source, info: info)
                self.audioPlayer?.setNowPlayingTrack(self.nowPlayingTrack(for: embed), for: self.playbackItemID(for: embed))
                if play { self.startPlayback(source: source, timedText: nil) }
                guard let identity else { return }
                await self.loadLevels(source: source, identity: identity, upTo: AudioWaveformStore.eagerBytes)
            } catch {
                guard let self, !Task.isCancelled, self.currentIdentity == identity else { return }
                self.isReadingTrack = false
                self.playsWhenRead = false
                self.showUnavailable(reason: Self.refusalWords(error, path: trackPath))
            }
        }
    }

    /// The last read of each source track this process made, by item: a card that mounts while
    /// its item plays takes its label, cover and waveform from here instead of the document's
    /// label. Bounded: only a playing item is ever looked up.
    private static var readTracks: [String: (source: AuthenticatedMediaSource, info: MediaInfo)] = [:]
    private static var readTrackOrder: [String] = []
    private static let readTrackLimit = 16

    private static func remember(_ itemID: String, source: AuthenticatedMediaSource, info: MediaInfo) {
        if readTracks.updateValue((source, info), forKey: itemID) == nil { readTrackOrder.append(itemID) }
        while readTrackOrder.count > readTrackLimit {
            readTracks[readTrackOrder.removeFirst()] = nil
        }
    }

    /// Shows a track's read: its label (the answer's words over the file's tags), its cover, and
    /// the waveform already decoded for its version.
    private func showRead(source: AuthenticatedMediaSource, info: MediaInfo) {
        currentSource = source
        mediaInfo = info
        mediaInfoSettled = true
        isUnavailable = false
        unavailableReason = nil
        levels = AudioWaveformStore.shared.cachedLevels(for: source)
        refreshCard()
    }

    /// What a card says for a track that did not answer: the server's own words, else why.
    static func refusalWords(_ error: Error, path: LiveDocumentSourcePath) -> String {
        if let refusal = error as? LiveDocumentSourceError {
            if !refusal.message.isEmpty { return refusal.message }
            // A server from before sources has no such route.
            if refusal.status == 404 { return "this server has no data sources" }
        }
        return "\(path.name) did not answer"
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
            // A source's play is the tap its read waits for: read it, then play. A source path
            // that names nothing keeps the grammar's words.
            if isSourceTrack {
                resolveTrack(thenPlay: true)
            } else {
                showUnavailable()
            }
            return
        }
        startPlayback(source: source, timedText: nil)
    }

    /// Starts this card's track unless it already plays or loads, then reads its whole waveform.
    private func startPlayback(source: AuthenticatedMediaSource, timedText: TimedText.LoadResult?) {
        guard let embed = currentEmbed, let audioPlayer else { return }
        let itemID = playbackItemID(for: embed)
        guard audioPlayer.playingItemID != itemID, audioPlayer.loadingItemID != itemID else { return }
        audioPlayer.toggleMediaPlayback(
            source: source,
            itemID: itemID,
            track: nowPlayingTrack(for: embed),
            timedText: timedText ?? .empty,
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
        let isTrack = isSourceTrack
        if isUnavailable {
            // A source's track is no file to open: its words are the card's.
            if !isTrack { openResourceReference(embed.reference) }
            return
        }
        let title = isTrack ? trackLabel(for: embed).title : (embed.filePath as NSString).lastPathComponent
        let itemID = playbackItemID(for: embed)
        let presentedTimedText = timedTextForPresentation(itemID: itemID)
        let loader = makeTimedTextLoader(for: embed)
        let shareSource = currentSource
        let shareSourceProvider = isTrack ? nil : sourceProvider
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
            openFile: isTrack ? nil : { [weak self] in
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
        guard let source = currentSource else {
            if isSourceTrack { resolveTrack(thenPlay: true) }
            return
        }
        startPlayback(source: source, timedText: timedText)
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
        // A source's file stays on the server, so nothing beside it can be found by path.
        guard let sidecarProvider, !isSourceTrack else { return nil }
        let filePath = embed.filePath
        let reference = embed.reference
        return {
            await sidecarProvider(filePath, .audio, reference)
        }
    }
}
