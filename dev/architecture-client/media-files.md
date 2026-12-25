# Oppi client architecture: Media, files, and sharing

Direction: readers, caches, drafts, and the editor stay in the app. In Pi Roam, files are Roam's own, and `oppi-roam` serves them in the shapes the app reads (`phone/browse.ts`). `datasource:` tracks come from the Oppi server alone.

Part of [Oppi client architecture](../architecture-client.md).

## Content access

- File previews and media use authenticated HTTP; the session WebSocket never carries raw media bytes. `AuthenticatedMediaSource` turns media requests into bearer-authenticated range requests.
- A `datasource:` track plays through `MarkdownResourceAccess.makeSourceTrack`, typed by each response; `AuthenticatedMediaSource.pinsVersion` pins `If-Range` and the resume key to the first `ETag`. Its item id is `AudioPlaybackItemID.dataSource`.
- `APIClient` builds every current-file read through one origin-aware builder: `GET/HEAD /files/current?origin=…`, with no capability check and no legacy fallback (iOS build 53 / server 0.51.0 minimum). Attachments and tool output keep their id routes. `HostFileResolvedPathHeaders` decodes the percent-encoded `X-Oppi-Resolved-Path`.
- `SessionContentAccess` (`Core/Networking/`) owns row content operations and origin routing; `ServerConnection` owns client install, auth, and lifecycle. It reads the current client each time an operation starts or resumes, waits at most 50 × 100 ms (cancellable), lets the current catalog runtime win over a row-captured one, keeps workspace, session, host, and attachment origins distinct, and holds no cache. File browsing does not use it. Its `reconnectSignal` is the route-commit signal for content rows: it observes the installed client, never polls; a row refetches at most once per commit.
- `SessionContentAccess.toolOutputAccess(sessionId:routeScope:)` is the one place tool-output transport is built (nil, without waiting, if client or scope is missing). Only `outputAvailability.source: "sidecar"` enables full output; Pi result truncation marks stored text preview-only. `ExpandedToolOutputLoader` is the sole loader and `ToolOutputStore` the sole store.
- `MarkdownResourceAccess` (`Core/Views/`) is the one value carrying a document's identity and providers; pass-through owners do not unpack it and leaf views take only the provider they need. Identity is compared; providers never are, and an equal identity skips the re-apply. `sourceFilePath` stays separate so relative links keep their base. The file browser and touched-file readers build their own value from their own routes.
- `SessionMediaAccess` (`Features/Chat/Timeline/Tool/`) carries a tool row's attachment and session-file providers only.
- **File-derived caches key on `FileVersion`** (`OppiCore/Models/FileVersion.swift`: read location + `ETag`), never path/URL alone; unversioned bytes are shown, never cached. Views show the last `FileVersionIndex` entry and revalidate on apply (`If-None-Match` → `304`). Owners: `MarkdownMediaCaches`, runway rasters, `InlineVideoStillFrameStore`, `AudioArtworkStore`, `AudioWaveformStore`, `VegaLiteChartLoader`, `ArtifactPreviews`, pin thumbnails, kept file-viewer players, `FileIndexStore`. Content-keyed caches need none.
- Every HTML page view (`HTMLRenderView`) and HTML PDF/image export (`FileShareService`) runs on a per-view `oppi-view://<uuid>/` origin (`SandboxWebSchemeHandler`: hosted CSP, import map for bundled libraries); its `PageSource` reads only the page's own folder (the server's workspace, revision, session, tool-row or host folder), or nothing for text with no file path. A server read sends the folder as `pageRoot`; the server (`server/src/page-folder-read.ts`) serves only files inside it by name and after symlinks, never dot paths or credential files, and nothing for a broad folder. The app reads a server folder only when `/server/info` advertises `capabilities.htmlPageFolders`; otherwise the page loads alone. `WKWebView` must never URL-load `/files/current*`. Relative links in host Markdown resolve against the source directory before classification. Sidecars go through `TimedText.access(for:)`.
- Hosted HTML CDN routing uses `oppi-cdn://<cdn-host>/` (`SandboxWebHTMLRewriter`, `SandboxWebCDNPolicy`, `SandboxWebCDNCache`, `SandboxWebCDNLoader`): exact-version assets from the four allowlisted CDNs fetch natively (ephemeral session, no cookies/headers, non-HTML only) into an immutable 100 MB disk cache; per-page Allow Internet is menu-only, never persisted, and export never inherits it. Known risk: bounded covert channel (≤64 uncached fetches × ≤256-char page-chosen paths, 50 MB handler cap, overshot by at most its 4 concurrent fetches × 10 MB) to the four CDNs / public download stats.

## Workspace file editing (iOS)

When the pencil shows and how Auto-Save gates writes: [Document editing](../architecture-client.md#document-editing).

- `APIClient.readFileForEditing` returns bytes and a strong `ETag` from one GET; `writeEditedFile` builds the only write: `PUT /files/current` with raw bytes and one concrete `If-Match`.
- Identity (`WorkspaceFileEditIdentity`) is server + owner + owner-relative path; a worktree never falls back to main. Draft keys are namespaced by owner (`storageKey`: `v1…`, `skill-v1…`, `pi-v1…`, `agent-v1…`, `schedule-v1…`), byte-identical to drafts already on disk.
- `WorkspaceFileEditSession` (`Features/FileBrowser/Editing/`) owns edit status; `WorkspaceFileEditOpening` decides initial buffer/draft state; `WorkspaceFileWriteQueue` serializes writes (one in flight, scoped by generation/epoch/token). `412` (conflict) and `404` (deleted) pause autosave while keeping the draft; `unknown` outcomes re-read to reconcile. Text stays exact UTF-8.
- `WorkspaceFileDraftStore` writes one protected file per identity in Application Support, never `UserDefaults`, before any network wait. A failed draft write is surfaced. A draft that cannot be applied is moved aside as `<key>.<ms>.unreadable`, never deleted. `WorkspaceFileEditSessionRegistry` reuses a live session per identity, so a file never gets a second writer.
- The editor (`WorkspaceFileEditorViewController`, one `CodeEditorTextView`) recolours and previews in place, so selection and undo survive. Every edit command is a pure `CodeTextEditing` function applied as one `replace` (one undo step); `VimEngine` never touches UIKit; `CodeEditorHighlightEngine` reparses incrementally, queries only the viewport, and drops results for older text; gutter and cursor overlays never touch storage, selection, or undo; nothing edits during marked text.

## Launch and intake

- Agent launch constraints are server-authored and authoritative; a rejected launch stays on the launch surface with the server's explanation. Terminal configuration stream closures are non-retryable.
- `StartQuickSessionIntent` runs in the main app. The share extension stages into the App Group, starts the session itself, and deletes staged files on success or cancel; its drafts never enter the main app.
- `AppOpener` holds the latest accepted Shortcuts/Siri/Control payload and presents it once App Lock, launch, and the shell are ready; a request while the sheet is open is dropped, never queued.

## Items of a server's places

Gated by `ServerConnection.offersPlaces`. The server picks an item's step from `PlaceItemPage.draws`; never branch on its `type` or name. `FileBrowserContentSource.item` is one read-only file per `rev`; a new one replaces it in place, never through `.loading`.

`WebPageViewController` signs each opening and gives it its own web view and in-memory store; never share a store, or log or save an address. `WebOrigin` alone decides main-frame loads, the certificate pin, and `piHost` senders. A page never leaves its place.

`ThingCard` is a server's thing in a chat: a chip in the draft, `mentions` on the wire, a card (`ThingCardView`). Whatever draws one asks `isBehindLock` first. "+" shows the server's `ChatOffer`s; never branch on an `id`.
