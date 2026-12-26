import Foundation

/// The clock a document's reads keep time by: when an answer was read, and the waits
/// until a block asks again (a live source's refresh, a file rewrite's retry and settle).
/// Tests inject one they advance by hand.
struct LiveSourceClock: Sendable {
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    var sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void = { due in
        try await Task.sleep(until: due, clock: .continuous)
    }

    static let live = Self()

    func sleep(for duration: Duration) async throws {
        try await sleepUntil(now().advanced(by: duration))
    }
}

/// Source identity plus deferred resource providers for one Markdown document.
///
/// The owner that knows a document's source (a timeline row, the file browser, a
/// touched-file reader) builds one value. Every renderer that hosts the document
/// (assistant prose, expanded tool Markdown, the full-screen reader, and its
/// streaming-to-complete swap) receives that same value and reads it. Renderers
/// never re-derive identity from whichever session, server, or workspace is
/// active when a callback fires.
///
/// The document's own location (`sourceFilePath`, line anchors) is deliberately
/// not part of this value. Relative links and images keep resolving against the
/// file that contains them, whatever origin later serves the bytes.
///
/// ## Identity
///
/// ``Identity`` is plain, `Equatable`, `Sendable` data fixed when the owner builds
/// the value. Renderers compare it to decide whether a re-render is needed, and
/// detached parsing captures it. Its fields are optional because owners do not
/// all know everything at once:
///
/// - a cached row can exist before the client or the workspace catalog is ready
///   (`serverBaseURL` and `workspaceID` unset);
/// - a session reports the path it read, often an absolute one, so `hostMount` is
///   what tells a document inside the workspace from a document on the host;
/// - a plain file or an export has no server context (``empty``).
///
/// It names where files come from, never which version of them: an equal
/// identity only spares a re-render of the same views. Every view that shows
/// a file (an image, a video still, a chart's data) finds its cached copy by
/// `FileVersion` and asks the server again each time it is applied, so a
/// changed file replaces the copy whatever this value compares.
///
/// ## Providers
///
/// Providers are closures that read one origin's bytes or media. `nil` means that
/// origin is unavailable to the owner, and the renderer shows its own unavailable
/// state. Availability is per provider: an unresolved workspace never removes the
/// host-file, session-file, or media providers.
///
/// Readiness classes are separate on purpose:
/// - Providers backed by `SessionContentAccess` resolve the client and the catalog
///   runtime when they run, so a row built before the client exists can still load
///   once it arrives. The source session's checkout is captured at construction; a
///   fetch-time lookup happens only when that captured worktree is nil. The workspace
///   is never re-derived from the session.
/// - `serverBaseURL` and a client-capturing `fetchWorkspaceFile` are fixed when the
///   owner builds the value. Workspace-relative image URLs need both, so an owner
///   without a client leaves them unset and builds a fresh value once one exists.
///
/// The value adds no lifecycle. Whatever retains it (a row configuration, a reader
/// payload, a reader body) retains its providers, which retain their owner's
/// adapter or client and nothing else.
///
/// It is deliberately not `Sendable`: providers are closures created and awaited by
/// main-actor UI code. Only ``Identity`` is `Sendable`, so detached parsing captures
/// that instead of the whole value.
struct MarkdownResourceAccess {
    /// Source identity bound at construction. Never mutated after an owner hands it out.
    struct Identity: Equatable, Sendable {
        let serverID: String?
        let workspaceID: String?
        /// Source-session checkout for workspace-origin URLs. Nil and `main` omit the query.
        let worktreeId: String?
        let sessionID: String?
        /// Sandbox origin keeps guest `/workspace/...` children on the session origin.
        let workspaceRuntime: WorkspaceRuntime?
        let serverBaseURL: URL?
        /// The folder the workspace is mounted at on the server host. A session reports
        /// the path it read, often an absolute one, so this is what tells a document
        /// inside the workspace from a document on the host (`documentFolder`).
        let hostMount: String?
        /// The folder a host document was opened from, where the document may be a link to a file elsewhere.
        let openedFolder: String?
        /// Reader-only: links inside the document keep the exact source-session file route
        /// instead of being reclassified against the active workspace.
        let routesFileReferencesThroughSession: Bool
        /// An image or PDF export's reads (`FileShareService.exportReads`): the server leaves
        /// credential files out of them (`APIClient.excludesCredentialFiles`). What they read
        /// is cached apart from the reader's, which does show those files.
        private(set) var excludesCredentialFiles = false
        /// What the document's `datasource:` paths may read: nothing until the person loads
        /// its live data, then with the document's control values (`LiveDocumentModel`).
        /// Part of the identity, so loading and a control change re-render the blocks.
        private(set) var liveData: LiveDocumentReads = .notLoaded

        init(
            serverID: String? = nil,
            workspaceID: String? = nil,
            worktreeId: String? = nil,
            sessionID: String? = nil,
            workspaceRuntime: WorkspaceRuntime? = nil,
            serverBaseURL: URL? = nil,
            hostMount: String? = nil,
            openedFolder: String? = nil,
            routesFileReferencesThroughSession: Bool = false
        ) {
            self.serverID = serverID
            self.workspaceID = workspaceID
            self.worktreeId = worktreeId
            self.sessionID = sessionID
            self.workspaceRuntime = workspaceRuntime
            self.serverBaseURL = serverBaseURL
            self.hostMount = hostMount
            self.openedFolder = openedFolder
            self.routesFileReferencesThroughSession = routesFileReferencesThroughSession
        }

        /// This source as an export reads it (`excludesCredentialFiles`).
        func excludingCredentialFiles() -> Self {
            var identity = self
            identity.excludesCredentialFiles = true
            return identity
        }

        /// This source with its document's live data as `liveData`.
        func reading(_ liveData: LiveDocumentReads) -> Self {
            var identity = self
            identity.liveData = liveData
            return identity
        }

        /// Whether `other` reads the same files from the same place, whatever each one's
        /// live data: a block redraws in place when only a control's value changed.
        func hasSameOrigin(as other: Self) -> Bool {
            reading(.notLoaded) == other.reading(.notLoaded)
        }

        /// The folder a document at `filePath` reads its relative links and images from.
        ///
        /// A document inside the workspace mount is a workspace file however it is
        /// spelled, so its folder is workspace-relative and `[[dev/x.md]]` still reads
        /// from the root. A document outside every mount — a host file, `~/...` — has no
        /// root to read from, so it keeps its own absolute folder and every relative
        /// path in it reads beside the note.
        func documentFolder(fromFilePath filePath: String?) -> String? {
            guard let expanded = filePath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !expanded.isEmpty else { return nil }
            // A mount the server spells from its own home (`~/workspace/oppi`) is the common
            // case, and the path a session reports is absolute: only the server can expand
            // that `~`, so the mount's tail decides (`workspaceRelativePath(serverHomeMount:)`).
            let document = expanded.workspaceRelativePath(serverHomeMount: hostMount) ?? expanded
            let folder = (document as NSString).deletingLastPathComponent
            return folder.isEmpty || folder == "." ? nil : folder
        }

        /// The folder on the server's computer a link of the document at `filePath` is tried from too, when it leads
        /// out of the workspace or names nothing beside the file itself (`MarkdownLinkInteractionSupport.classify`).
        func hostFolder(ofFilePath filePath: String?) -> String? {
            if let openedFolder { return openedFolder }
            guard filePath != nil, worktreeId == nil, let hostMount, !hostMount.isEmpty else { return nil }
            guard let folder = documentFolder(fromFilePath: filePath) else { return hostMount }
            return folder.hasPrefix("/") || folder.hasPrefix("~") ? nil : hostMount + "/" + folder
        }
    }

    /// A file read for a cache: the caller passes the version it holds (or nil),
    /// and gets new bytes with their version or `.notModified` (`FileRead`).
    typealias FetchWorkspaceFile = (_ workspaceID: String, _ path: String, _ held: FileVersion?) async throws -> FileRead
    typealias FetchSessionFile = (
        _ workspaceID: String, _ sessionID: String, _ path: String, _ held: FileVersion?
    ) async throws -> FileRead
    typealias FetchHostFile = (_ path: String, _ held: FileVersion?) async throws -> FileRead
    /// One read of a plugin's source on the document's server (`datasource:` paths), with the
    /// document's control values as defaults. Throws `LiveDocumentSourceError` for a refusal.
    typealias FetchSource = (
        _ path: LiveDocumentSourcePath, _ defaults: [String: String], _ held: FileVersion?
    ) async throws -> LiveDocumentSourceRead
    /// The track an audio source on the document's server answers (`datasource:` paths that end
    /// `.audio`), as a range-served media source with its label beside it. Sends nothing.
    typealias MakeSourceTrack = (
        _ path: LiveDocumentSourcePath, _ defaults: [String: String]
    ) async throws -> AuthenticatedMediaSource

    let identity: Identity
    /// Workspace-relative file bytes for `(workspaceID, path)`.
    let fetchWorkspaceFile: FetchWorkspaceFile?
    /// Session-file bytes for `(workspaceID, sessionID, path)`.
    let fetchSessionFile: FetchSessionFile?
    /// Owner-host file bytes. Sandbox owners remap guest POSIX paths.
    let fetchHostFile: FetchHostFile?
    /// A source read on the document's server; nil where no server is known.
    let fetchSource: FetchSource?
    /// An audio source's track on the document's server; nil where no server is known.
    let makeSourceTrack: MakeSourceTrack?
    let makeMarkdownVideoSource: MarkdownVideoMediaSourceProvider?
    let makeMarkdownAudioSource: MarkdownAudioMediaSourceProvider?
    let makeMarkdownUSDZFile: MarkdownUSDZFileProvider?
    /// Reads an embedded HTML page and names the folder its own files load from.
    let loadMarkdownPage: LivePageProvider?
    let makeTimedTextSidecar: TimedTextSidecarProvider?
    /// Shared playback owner for Markdown audio strips.
    let audioPlayer: AudioPlayerService?
    /// Clock and refresh cadence for `datasource:` reads.
    let liveSourceClock: LiveSourceClock

    init(
        identity: Identity = Identity(),
        fetchWorkspaceFile: FetchWorkspaceFile? = nil,
        fetchSessionFile: FetchSessionFile? = nil,
        fetchHostFile: FetchHostFile? = nil,
        fetchSource: FetchSource? = nil,
        makeSourceTrack: MakeSourceTrack? = nil,
        makeMarkdownVideoSource: MarkdownVideoMediaSourceProvider? = nil,
        makeMarkdownAudioSource: MarkdownAudioMediaSourceProvider? = nil,
        makeMarkdownUSDZFile: MarkdownUSDZFileProvider? = nil,
        loadMarkdownPage: LivePageProvider? = nil,
        makeTimedTextSidecar: TimedTextSidecarProvider? = nil,
        audioPlayer: AudioPlayerService? = nil,
        liveSourceClock: LiveSourceClock = .live
    ) {
        self.identity = identity
        self.fetchWorkspaceFile = fetchWorkspaceFile
        self.fetchSessionFile = fetchSessionFile
        self.fetchHostFile = fetchHostFile
        self.fetchSource = fetchSource
        self.makeSourceTrack = makeSourceTrack
        self.makeMarkdownVideoSource = makeMarkdownVideoSource
        self.makeMarkdownAudioSource = makeMarkdownAudioSource
        self.makeMarkdownUSDZFile = makeMarkdownUSDZFile
        self.loadMarkdownPage = loadMarkdownPage
        self.makeTimedTextSidecar = makeTimedTextSidecar
        self.audioPlayer = audioPlayer
        self.liveSourceClock = liveSourceClock
    }

    /// No source and no providers: exports and plain files.
    static var empty: Self { Self() }

    /// The same providers reading the document's live data as `liveData`.
    func reading(_ liveData: LiveDocumentReads) -> Self {
        guard liveData != identity.liveData else { return self }
        return Self(
            identity: identity.reading(liveData),
            fetchWorkspaceFile: fetchWorkspaceFile,
            fetchSessionFile: fetchSessionFile,
            fetchHostFile: fetchHostFile,
            fetchSource: fetchSource,
            makeSourceTrack: makeSourceTrack,
            makeMarkdownVideoSource: makeMarkdownVideoSource,
            makeMarkdownAudioSource: makeMarkdownAudioSource,
            makeMarkdownUSDZFile: makeMarkdownUSDZFile,
            loadMarkdownPage: loadMarkdownPage,
            makeTimedTextSidecar: makeTimedTextSidecar,
            audioPlayer: audioPlayer,
            liveSourceClock: liveSourceClock
        )
    }
}
