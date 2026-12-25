import LinkPresentation
import PDFKit
import UIKit

/// What a place's tile shows beyond its name: a file's first page or picture,
/// a folder's size and first items, a web page's title and pictures, or that
/// it is no longer there.
struct PinPreview: Equatable, Sendable {
    /// A file's thumbnail, a web page's image.
    var image: UIImage?
    /// A web page's icon.
    var icon: UIImage?
    /// A web page's title.
    var title: String?
    /// "PDF · 2 pages · 277.9 KB", "9 items".
    var detail: String?
    /// A Markdown or Org file's own one-line summary (`PinPreviewStore.documentTop`).
    var summary: String?
    /// When a Markdown or Org file last changed, for a tile without a summary.
    var modifiedAt: Date?
    /// A folder's first items, folders first.
    var children: [FileEntry] = []
    /// The server answered that the file, folder, or session is not
    /// there (a 404), as a pin's `missing` status says.
    var isMissing = false

    static let missing = Self(isMissing: true)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.image === rhs.image && lhs.icon === rhs.icon && lhs.title == rhs.title
            && lhs.detail == rhs.detail && lhs.summary == rhs.summary && lhs.modifiedAt == rhs.modifiedAt
            && lhs.children == rhs.children && lhs.isMissing == rhs.isMissing
    }
}

/// Reads each place's preview the first time a screen asks for it, and again
/// after `refresh()` (each time the screen appears). The Pinned screen and an
/// extension's tiles both read through it. Observed: a screen that
/// reads `preview(for:)` in `updateProperties()` redraws when one arrives,
/// and keeps the one it has until the next read answers.
///
/// Thumbnails are the expensive part, so they live in `cache` for the app's
/// life under the file's `FileVersion` (its `ETag`, read with a `HEAD`): an
/// unchanged file is never read again, a changed one is. PDF pages and
/// pictures render off the main actor; a Markdown or Org page renders with
/// the reader's own view (UIKit, so on the main actor), one file at a time,
/// and is kept under the theme it was drawn in as well.
@MainActor @Observable
final class PinPreviewStore {
    private(set) var previews: [String: PinPreview] = [:]
    @ObservationIgnored private var started: Set<String> = []

    /// The largest file read for a thumbnail.
    nonisolated static let thumbnailLimit = 30 * 1024 * 1024
    /// The largest Markdown or Org file read for a snapshot of its page.
    nonisolated static let documentLimit = 256 * 1024
    /// A thumbnail's longer side, in pixels.
    nonisolated static let thumbnailPixels: CGFloat = 480
    /// Thumbnails and page metadata by server, pin, and file version.
    private static let cache = NSCache<NSString, PreviewBox>()
    /// File reads under way, by their `cache` key: a `refresh()` while one
    /// runs waits for it instead of reading and drawing the same version again.
    private static var inFlight: [String: Task<PinPreview?, Error>] = [:]

    private final class PreviewBox {
        let preview: PinPreview
        init(_ preview: PinPreview) { self.preview = preview }
    }

    /// The preview read so far for `route` on `serverId`; starts reading it
    /// the first time, or the first time since `refresh()`. `checksPresence`
    /// also asks whether a file or session is still there (a pin's list read
    /// already says, an extension's tile has no one else to ask); a folder's
    /// read says so either way.
    func preview(for route: PaneRoute, serverId: String, connection: ServerConnection, checksPresence: Bool) -> PinPreview? {
        guard !ScopedLockService.shared.isLocked(
            PaneEntries.lockTarget(PaneStackEntry(serverId: serverId, route: route))
        ) else { return nil }
        let key = "\(serverId)|\(route.pinKey)"
        if !started.contains(key), let api = connection.apiClient {
            started.insert(key)
            let target = route
            let reads = Self.pageReads(route, serverId: serverId, connection: connection, api: api)
            Task { [weak self] in
                let preview: PinPreview?
                do {
                    preview = try await Self.load(
                        target, serverId: serverId, key: key, checksPresence: checksPresence, api: api, pageReads: reads
                    )
                } catch {
                    // A read that did not finish (a connection still settling,
                    // a lost request) is not the place's answer: forget it, so
                    // the next draw reads again instead of keeping the file
                    // icon until the app launches again.
                    self?.started.remove(key)
                    return
                }
                // Nil is the place's answer (a file with no thumbnail, one over
                // the cap): kept until `refresh()`, never read again per draw.
                guard let self, let preview, previews[key] != preview else { return }
                previews[key] = preview
            }
        }
        return previews[key]
    }

    /// Reads every preview again the next time it is asked for.
    func refresh() {
        ThingNames.shared.refresh()
        started.removeAll()
    }

    /// What a Markdown or Org page's charts, tables and pictures may read:
    /// what its reader reads, with the workspace's runtime and a session's
    /// workspace (`WorkspaceLinkedFileViewController.viewerConfiguration`,
    /// `PaneEntries`). A session the app does not know opens no reader, so its
    /// page reads nothing beside it. A workspace the app has not loaded yet
    /// opens no reader either: `nil`, a page drawn with no reads and kept
    /// only until the next `refresh()`. Never a `datasource:` path: the reader
    /// asks first ("Load live data"), and a preview draws those blocks as the
    /// reader does before that.
    private static func pageReads(
        _ route: PaneRoute, serverId: String, connection: ServerConnection, api: APIClient
    ) -> MarkdownResourceAccess? {
        guard case .file(let origin, _, _) = route else { return .empty }
        func runtime(_ workspaceId: String) -> WorkspaceRuntime? {
            connection.workspaceStore.workspaces.first { $0.id == workspaceId }?.runtime
        }
        let reads: FileViewerFileAccess
        switch origin {
        case .host:
            reads = FileViewerFileAccess(
                source: .hostFile, serverId: serverId, workspaceId: "", worktreeId: nil, sessionId: nil, workspaceRuntime: nil
            )
        case .workspace(let id, let worktree):
            guard let workspace = connection.workspaceStore.workspaces.first(where: { $0.id == id }) else { return nil }
            reads = FileViewerFileAccess(
                source: .workspaceFile, serverId: serverId, workspaceId: id, worktreeId: worktree, sessionId: nil,
                workspaceRuntime: workspace.runtime
            )
        case .session(let id):
            guard let workspaceId = connection.sessionStore.session(id: id)?.workspaceId else { return .empty }
            reads = FileViewerFileAccess(
                source: .sessionFile(sessionId: id), serverId: serverId, workspaceId: workspaceId, worktreeId: nil,
                sessionId: id, workspaceRuntime: runtime(workspaceId)
            )
        }
        let all = reads.markdownResourceAccess(api: api, audioPlayer: nil)
        return MarkdownResourceAccess(
            identity: all.identity, fetchWorkspaceFile: all.fetchWorkspaceFile,
            fetchSessionFile: all.fetchSessionFile, fetchHostFile: all.fetchHostFile
        )
    }

    /// The place's preview; nil when it has none to show. Throws when a file's,
    /// a folder's or a web page's read did not finish.
    private static func load(
        _ route: PaneRoute, serverId: String, key: String, checksPresence: Bool, api: APIClient,
        pageReads: MarkdownResourceAccess?
    ) async throws -> PinPreview? {
        switch route {
        case .file(let origin, let path, _):
            let current: APIClient.CurrentFileOrigin = switch origin {
            case .host: .host
            case .workspace(let id, let worktree): .workspace(workspaceId: id, worktreeId: worktree)
            case .session(let id): .session(sessionId: id)
            }
            return try await file(current, path: path, key: key, checksPresence: checksPresence, api: api, resourceAccess: pageReads)
        case .hostFiles(let path):
            return try await folder { after in
                try await api.listHostDirectory(path: FileBrowserHostHomePath.directoryPath(rawPath: path ?? "~"), after: after)
            }
        case .files(let workspace, let path):
            return try await folder { after in
                try await api.listWorkspaceDirectory(workspaceId: workspace, path: path.map { $0 + "/" } ?? "", after: after)
            }
        case .browser(let url):
            return try await page(url, key: key)
        case .session(let id), .thread(let id), .panel(let id?, _, _, _):
            return checksPresence ? await session(id, api: api) : nil
        case .thing(let id):
            guard checksPresence else { return nil }
            do {
                _ = try await api.thing(id)
                return nil
            } catch where isNotFound(error) {
                return .missing
            }
        default:
            return nil
        }
    }

    /// Whether `error` is the server's answer that the place is not there.
    nonisolated private static func isNotFound(_ error: Error) -> Bool {
        switch error as? APIError {
        case .server(404, _), .codedServer(404, _, _): true
        default: false
        }
    }

    // MARK: Sessions

    /// Nothing to show beyond the name; only whether the session is gone.
    private static func session(_ id: String, api: APIClient) async -> PinPreview? {
        do {
            _ = try await api.getSessionRecord(sessionId: id)
            return nil
        } catch {
            return isNotFound(error) ? .missing : nil
        }
    }

    // MARK: Files

    /// Whether a file's preview is a page (a PDF's, a Markdown or Org
    /// document's) rather than a picture.
    nonisolated static func previewIsPage(path: String) -> Bool {
        switch Thumbnail(path: path) {
        case .pdf, .markdown, .org: true
        case .image, nil: false
        }
    }

    private enum Thumbnail {
        case pdf, image, markdown, org

        var isDocument: Bool { self == .markdown || self == .org }

        init?(path: String) {
            switch (path as NSString).pathExtension.lowercased() {
            case "pdf": self = .pdf
            case "md", "markdown": self = .markdown
            case "org": self = .org
            case "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tiff", "tif", "bmp": self = .image
            default: return nil
            }
        }
    }

    /// A file's thumbnail and its size, read once per version; a file the
    /// server says is not there is `missing`. Without `checksPresence`, only
    /// a file with a thumbnail is asked about. With no `resourceAccess` yet,
    /// the read is neither shared nor kept. Throws when a request failed.
    private static func file(
        _ origin: APIClient.CurrentFileOrigin, path: String, key: String, checksPresence: Bool, api: APIClient,
        resourceAccess: MarkdownResourceAccess?
    ) async throws -> PinPreview? {
        guard checksPresence || Thumbnail(path: path) != nil else { return nil }
        guard let head = try await api.currentFileHead(origin, path: path) else { return .missing }
        guard let kind = Thumbnail(path: path) else { return nil }
        // No stated size cannot be shown to be under the cap.
        guard let byteCount = head.byteCount, byteCount <= (kind.isDocument ? Int64(documentLimit) : Int64(thumbnailLimit)) else {
            return kind.isDocument ? PinPreview(modifiedAt: head.modifiedAt) : nil
        }
        guard resourceAccess != nil, let headKey = head.version.map({ cacheKey(key, $0, kind: kind) }) else {
            return try await read(origin, path: path, kind: kind, key: key, modifiedAt: head.modifiedAt, api: api, resourceAccess: resourceAccess)
        }
        if let cached = cache.object(forKey: headKey as NSString) { return cached.preview }
        if let running = inFlight[headKey] { return try await running.value }
        let reading = Task {
            try await read(origin, path: path, kind: kind, key: key, modifiedAt: head.modifiedAt, api: api, resourceAccess: resourceAccess)
        }
        inFlight[headKey] = reading
        defer { inFlight[headKey] = nil }
        return try await reading.value
    }

    /// A thumbnail's key in `cache`: its pin and file version, and for a
    /// Markdown or Org page the theme it is drawn in.
    private static func cacheKey(_ key: String, _ version: FileVersion, kind: Thumbnail) -> String {
        kind.isDocument ? "\(key)|\(version.cacheKey)|\(ThemeRuntimeState.currentThemeID().rawValue)" : "\(key)|\(version.cacheKey)"
    }

    /// Reads the file and draws its thumbnail, kept under the bytes' own
    /// version: the file may have changed since the HEAD. A page drawn with
    /// no `resourceAccess` yet is not kept.
    private static func read(
        _ origin: APIClient.CurrentFileOrigin, path: String, kind: Thumbnail, key: String, modifiedAt: Date?, api: APIClient,
        resourceAccess: MarkdownResourceAccess?
    ) async throws -> PinPreview? {
        let read = try await api.currentFileRead(origin, path: path)
        guard let data = read.data else { return nil }
        let size = SessionFormatting.byteCount(data.count)
        let preview: PinPreview? = switch kind {
        case .markdown, .org:
            await documentPreview(data, path: path, isOrg: kind == .org, modifiedAt: modifiedAt, resourceAccess: resourceAccess ?? .empty)
        case .pdf, .image:
            await Task.detached(priority: .utility) { () -> PinPreview? in
                kind == .pdf ? pdfPreview(data, size: size)
                    : imagePreview(data, size: size, ext: (path as NSString).pathExtension.uppercased())
            }.value
        }
        if let preview, let version = read.version, resourceAccess != nil {
            cache.setObject(PreviewBox(preview), forKey: cacheKey(key, version, kind: kind) as NSString)
        }
        return preview
    }

    /// The page a Markdown or Org snapshot draws: a phone reader's width, so
    /// its type stays legible shrunk into a tile, in the tile artwork's shape,
    /// so its top fills the tile as a PDF page does.
    private static let documentPage = FileShareService.MarkdownExportPage(
        contentWidth: 320, scale: thumbnailPixels / 348, horizontalPadding: 14, verticalPadding: 12,
        pageHeight: 254, maxPages: 1
    )
    /// The most of a document drawn: about what `documentPage` shows.
    nonisolated static let documentPrefix = 1_500
    /// The render the next one waits for: one document at a time.
    private static var lastRender: Task<UIImage?, Never>?

    /// The top of the page as the reader draws it, the file's summary, and
    /// when it changed. Bytes that are not UTF-8 text, or a file that grew
    /// past `documentLimit` since its HEAD, get only when it changed, as a
    /// file over the cap does.
    private static func documentPreview(
        _ data: Data, path: String, isOrg: Bool, modifiedAt: Date?, resourceAccess: MarkdownResourceAccess
    ) async -> PinPreview {
        guard data.count <= documentLimit, let text = String(data: data, encoding: .utf8) else {
            return PinPreview(modifiedAt: modifiedAt)
        }
        let top = documentTop(text, isOrg: isOrg)
        let previous = lastRender
        let render = Task { @MainActor () -> UIImage? in
            _ = await previous?.value
            let markdown = isOrg ? DocumentRenderPipeline.orgToMarkdown(top.body, documentPath: path) : top.body
            let page = await FileShareService.markdownExportImage(
                document: markdown, sourceFilePath: path, resourceAccess: resourceAccess, page: documentPage
            )
            return page.size.height < documentPage.pageHeight ? page : fadingOut(page)
        }
        lastRender = render
        return PinPreview(image: await render.value, summary: top.summary, modifiedAt: modifiedAt)
    }

    /// A full page with its bottom fading into its background, so the crop
    /// reads as the page going on rather than a line cut through.
    private static func fadingOut(_ page: UIImage) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = page.scale
        let size = page.size
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            page.draw(at: .zero)
            let background = FileShareService.currentBackgroundColor
            guard let gradient = CGGradient(
                colorsSpace: nil, colors: [background.withAlphaComponent(0).cgColor, background.cgColor] as CFArray, locations: [0, 1]
            ) else { return }
            let fade = size.height * 0.2
            context.cgContext.drawLinearGradient(
                gradient, start: CGPoint(x: 0, y: size.height - fade), end: CGPoint(x: 0, y: size.height), options: []
            )
        }
    }

    /// A document's summary line and the start of what its page draws.
    /// Org: `#+SUMMARY:`, else `#+DESCRIPTION:`, before the first heading;
    /// the keyword line that supplied the summary is left out of the page.
    /// Markdown: the YAML front matter's one-line `summary:`, else
    /// `description:` (`LiveDocumentFrontMatter.block`, `LiveDocumentYAML`);
    /// the front matter itself is left out of the page. Only the first
    /// `documentPrefix` characters are drawn, to the last paragraph's end: a
    /// snapshot shows the top of the page.
    nonisolated static func documentTop(_ text: String, isOrg: Bool) -> (summary: String?, body: String) {
        var summary: String?
        var body = Substring(text)
        if isOrg {
            var found: (summary: String, line: Substring)?
            var description: (summary: String, line: Substring)?
            // As characters, a carriage return and line feed are one newline.
            for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                if line.hasPrefix("* ") { break }
                func value(_ key: String) -> (summary: String, line: Substring)? {
                    guard line.lowercased().hasPrefix("#+\(key):") else { return nil }
                    let value = line.dropFirst(key.count + 3).trimmingCharacters(in: .whitespaces)
                    return value.isEmpty ? nil : (value, line)
                }
                found = found ?? value("summary")
                description = description ?? value("description")
            }
            if let (value, line) = found ?? description {
                summary = value
                // The line and its newline.
                let end = line.endIndex < text.endIndex ? text.index(after: line.endIndex) : line.endIndex
                body = text[..<line.startIndex] + text[end...]
            }
        } else if let frontMatter = LiveDocumentFrontMatter.block(of: text) {
            summary = LiveDocumentYAML.text(of: "summary", in: frontMatter.yaml)
                ?? LiveDocumentYAML.text(of: "description", in: frontMatter.yaml)
            body = text[frontMatter.end...]
        }
        guard body.count > documentPrefix else { return (summary, String(body)) }
        var top = body.prefix(documentPrefix).replacingOccurrences(of: "\r\n", with: "\n")
        if let paragraph = top.range(of: "\n\n", options: .backwards) { top = String(top[..<paragraph.lowerBound]) }
        return (summary, top)
    }

    /// A PDF's first page, its longer side `pixels`, and how many it has; nil for one that can't be
    /// read or is locked.
    nonisolated static func firstPage(ofPDF data: Data, pixels: CGFloat) -> (image: UIImage, pageCount: Int)? {
        guard let document = PDFDocument(data: data), !document.isLocked, let page = document.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .cropBox)
        let scale = pixels / max(bounds.width, bounds.height, 1)
        let image = page.thumbnail(of: CGSize(width: bounds.width * scale, height: bounds.height * scale), for: .cropBox)
        return (image, document.pageCount)
    }

    /// The first page and the page count.
    nonisolated private static func pdfPreview(_ data: Data, size: String) -> PinPreview? {
        guard let (image, pageCount) = firstPage(ofPDF: data, pixels: thumbnailPixels) else { return nil }
        let pages = pageCount == 1 ? String(localized: "1 page") : String(localized: "\(pageCount) pages")
        return PinPreview(image: image, detail: "PDF \u{00B7} \(pages) \u{00B7} \(size)")
    }

    /// The picture, scaled down, and its pixel size.
    nonisolated private static func imagePreview(_ data: Data, size: String, ext: String) -> PinPreview? {
        guard let image = UIImage(data: data) else { return nil }
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let scale = min(1, thumbnailPixels / max(pixels.width, pixels.height, 1))
        let thumbnail = image.preparingThumbnail(of: CGSize(width: pixels.width * scale, height: pixels.height * scale)) ?? image
        return PinPreview(image: thumbnail, detail: "\(ext) \u{00B7} \(Int(pixels.width))\u{00D7}\(Int(pixels.height)) \u{00B7} \(size)")
    }

    // MARK: Folders

    /// The first page's count (with a + when more follow) and first items;
    /// hidden items are not counted.
    private static func folder(_ list: (String?) async throws -> DirectoryListingResponse) async throws -> PinPreview {
        let page: DirectoryListingResponse
        do {
            page = try await list(nil)
        } catch {
            if isNotFound(error) { return .missing }
            throw error
        }
        let visible = page.entries.filter { !$0.name.hasPrefix(".") }
        let items = switch (visible.count, page.truncated) {
        case (let count, true): String(localized: "\(count)+ items")
        case (0, false): String(localized: "Empty")
        case (1, false): String(localized: "1 item")
        case (let count, false): String(localized: "\(count) items")
        }
        let ordered = visible.sorted { lhs, rhs in
            lhs.isDirectory != rhs.isDirectory ? lhs.isDirectory : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return PinPreview(detail: items, children: Array(ordered.prefix(4)))
    }

    // MARK: Web pages

    /// The page's title, icon, and image, as a shared link shows them.
    private static func page(_ url: URL, key: String) async throws -> PinPreview {
        if let cached = cache.object(forKey: key as NSString) { return cached.preview }
        let provider = LPMetadataProvider()
        provider.timeout = 10
        let metadata = try await provider.startFetchingMetadata(for: url)
        let title = metadata.title
        let image = await Self.image(metadata.imageProvider)
        let icon = await Self.image(metadata.iconProvider)
        let preview = PinPreview(image: image, icon: icon, title: title)
        cache.setObject(PreviewBox(preview), forKey: key as NSString)
        return preview
    }

    private static func image(_ provider: NSItemProvider?) async -> UIImage? {
        guard let provider, provider.canLoadObject(ofClass: UIImage.self) else { return nil }
        let image = await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: UIImage.self) { object, _ in
                continuation.resume(returning: object as? UIImage)
            }
        }
        guard let image else { return nil }
        let scale = min(1, thumbnailPixels / max(image.size.width * image.scale, image.size.height * image.scale, 1))
        return await image.byPreparingThumbnail(ofSize: CGSize(width: image.size.width * image.scale * scale, height: image.size.height * image.scale * scale)) ?? image
    }
}
