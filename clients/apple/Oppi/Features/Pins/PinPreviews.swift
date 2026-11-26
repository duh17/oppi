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
    /// A folder's first items, folders first.
    var children: [FileEntry] = []
    /// The server answered that the file, folder, or session is not
    /// there (a 404), as a pin's `missing` status says.
    var isMissing = false

    static let missing = Self(isMissing: true)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.image === rhs.image && lhs.icon === rhs.icon && lhs.title == rhs.title
            && lhs.detail == rhs.detail && lhs.children == rhs.children && lhs.isMissing == rhs.isMissing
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
/// pictures render off the main actor.
@MainActor @Observable
final class PinPreviewStore {
    private(set) var previews: [String: PinPreview] = [:]
    @ObservationIgnored private var started: Set<String> = []

    /// The largest file read for a thumbnail.
    nonisolated static let thumbnailLimit = 30 * 1024 * 1024
    /// A thumbnail's longer side, in pixels.
    nonisolated static let thumbnailPixels: CGFloat = 480
    /// Thumbnails and page metadata by server, pin, and file version.
    private static let cache = NSCache<NSString, PreviewBox>()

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
        let key = "\(serverId)|\(route.pinKey)"
        if !started.contains(key), let api = connection.apiClient {
            started.insert(key)
            let target = route
            Task { [weak self] in
                guard let preview = await Self.load(target, serverId: serverId, key: key, checksPresence: checksPresence, api: api)
                else { return }
                if self?.previews[key] != preview { self?.previews[key] = preview }
            }
        }
        return previews[key]
    }

    /// Reads every preview again the next time it is asked for.
    func refresh() {
        started.removeAll()
    }

    private static func load(
        _ route: PaneRoute, serverId: String, key: String, checksPresence: Bool, api: APIClient
    ) async -> PinPreview? {
        switch route {
        case .file(let origin, let path, _):
            let current: APIClient.CurrentFileOrigin = switch origin {
            case .host: .host(controlSessionId: nil)
            case .workspace(let id, let worktree): .workspace(workspaceId: id, worktreeId: worktree)
            case .session(let id): .session(sessionId: id)
            }
            return await file(current, path: path, key: key, checksPresence: checksPresence, api: api)
        case .hostFiles(let path):
            return await folder { after in
                try await api.listHostDirectory(path: FileBrowserHostHomePath.directoryPath(rawPath: path ?? "~"), after: after)
            }
        case .files(let workspace, let path):
            return await folder { after in
                try await api.listWorkspaceDirectory(workspaceId: workspace, path: path.map { $0 + "/" } ?? "", after: after)
            }
        case .browser(let url):
            return await page(url, key: key)
        case .session(let id), .thread(let id), .panel(let id, _):
            return checksPresence ? await session(id, api: api) : nil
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

    private enum Thumbnail {
        case pdf, image

        init?(path: String) {
            switch (path as NSString).pathExtension.lowercased() {
            case "pdf": self = .pdf
            case "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tiff", "tif", "bmp": self = .image
            default: return nil
            }
        }
    }

    /// A file's thumbnail and its size, read once per version; a file the
    /// server says is not there is `missing`. Without `checksPresence`, only
    /// a file with a thumbnail is asked about.
    private static func file(
        _ origin: APIClient.CurrentFileOrigin, path: String, key: String, checksPresence: Bool, api: APIClient
    ) async -> PinPreview? {
        guard checksPresence || Thumbnail(path: path) != nil else { return nil }
        let head: RemoteFileHead
        do {
            guard let found = try await api.currentFileHead(origin, path: path) else { return .missing }
            head = found
        } catch {
            return nil
        }
        // No stated size cannot be shown to be under the cap.
        guard let kind = Thumbnail(path: path), let byteCount = head.byteCount, byteCount <= thumbnailLimit else { return nil }
        let cacheKey = head.version.map { "\(key)|\($0.cacheKey)" as NSString }
        if let cacheKey, let cached = cache.object(forKey: cacheKey) { return cached.preview }
        // The bytes' own version keys the thumbnail: the file may have changed since the HEAD.
        guard let read = try? await api.currentFileRead(origin, path: path), let data = read.data else { return nil }
        let size = SessionFormatting.byteCount(data.count)
        let preview = await Task.detached(priority: .utility) { () -> PinPreview? in
            switch kind {
            case .pdf: return pdfPreview(data, size: size)
            case .image: return imagePreview(data, size: size, ext: (path as NSString).pathExtension.uppercased())
            }
        }.value
        if let preview, let version = read.version {
            cache.setObject(PreviewBox(preview), forKey: "\(key)|\(version.cacheKey)" as NSString)
        }
        return preview
    }

    /// The first page and the page count.
    nonisolated private static func pdfPreview(_ data: Data, size: String) -> PinPreview? {
        guard let document = PDFDocument(data: data), let page = document.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .cropBox)
        let scale = thumbnailPixels / max(bounds.width, bounds.height, 1)
        let image = page.thumbnail(of: CGSize(width: bounds.width * scale, height: bounds.height * scale), for: .cropBox)
        let pages = document.pageCount == 1 ? String(localized: "1 page") : String(localized: "\(document.pageCount) pages")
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
    private static func folder(_ list: (String?) async throws -> DirectoryListingResponse) async -> PinPreview? {
        let page: DirectoryListingResponse
        do {
            page = try await list(nil)
        } catch {
            return isNotFound(error) ? .missing : nil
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
    private static func page(_ url: URL, key: String) async -> PinPreview? {
        if let cached = cache.object(forKey: key as NSString) { return cached.preview }
        let provider = LPMetadataProvider()
        provider.timeout = 10
        guard let metadata = try? await provider.startFetchingMetadata(for: url) else { return nil }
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
