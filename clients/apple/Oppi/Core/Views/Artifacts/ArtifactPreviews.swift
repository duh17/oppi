import CryptoKit
import ImageIO
import UIKit

/// Reads the files of one place for their previews. Whoever knows where an artifact comes from
/// makes it: a chat (`MarkdownResourceAccess.artifacts`), a page, an Inbox.
struct ArtifactLoader {
    /// Tells this place's files from another's of the same path.
    let origin: String
    /// The file's bytes, or that the version held is still the newest.
    let read: (_ file: ArtifactFile, _ held: FileVersion?) async throws -> FileRead
    /// A clip as the app's player reads it, piece by piece.
    let media: (_ file: ArtifactFile) async throws -> AuthenticatedMediaSource
}

/// What `ArtifactPreviewView` draws of an artifact, made as small as it is drawn and kept while
/// it is read again.
@MainActor
enum ArtifactPreviews {
    struct Preview {
        let image: UIImage
        /// A clip's, in seconds.
        var length: TimeInterval?
    }

    /// How large one is drawn, and in whose colours.
    private struct Canvas {
        let pixels: CGFloat
        let scale: CGFloat
        let theme: ThemeID

        var side: CGFloat { pixels / scale }
        var text: ArtifactTextDrawing { ArtifactTextDrawing(side: side, scale: scale, theme: theme) }
    }

    private typealias Maker = @MainActor (ArtifactFile, ArtifactLoader, Canvas, _ held: Held?) async throws -> Held

    /// THE place where a kind of file gets its preview. One without any is drawn as its sign, name,
    /// type and size, and so is a file in which its maker finds nothing to draw.
    private static func maker(for kind: ArtifactFile.Kind) -> Maker? {
        switch kind {
        case .picture: picture
        case .drawing: drawing
        case .clip: clip
        case .page: page
        case .document: document
        case .table: table
        case .diff: diff
        case .model: model
        case .sound, .file: nil
        }
    }

    static func hasPreview(_ kind: ArtifactFile.Kind) -> Bool { maker(for: kind) != nil }

    /// The theme a kind's previews are drawn in; nil for one that has its own colours.
    static func theme(for kind: ArtifactFile.Kind) -> ThemeID? {
        switch kind {
        case .drawing, .page, .document, .table, .diff, .model: ThemeRuntimeState.currentThemeID()
        case .picture, .clip, .sound, .file: nil
        }
    }

    /// Why a preview isn't there, in words for the person.
    enum Trouble: Error, Equatable {
        case changed, gone, tooLarge, failed

        init(_ error: Error) {
            let status: Int? = switch error {
            case APIError.server(let status, _), APIError.codedServer(let status, _, _): status
            case FileDownloadError.rejected(let status, _): status
            default: nil
            }
            self = switch status {
            case 409: .changed
            case 404: .gone
            case 413: .tooLarge
            default: .failed
            }
        }

        var words: String {
            switch self {
            case .changed: "Changed since it was asked"
            case .gone: "No longer there"
            case .tooLarge: "Too large to show here"
            case .failed: "Couldn\u{2019}t load"
            }
        }

        /// Only a failed read may go better the next time.
        var canRetry: Bool { self == .failed }
    }

    /// These are read whole before they are made small; a larger one is opened on purpose.
    nonisolated static let largestPicture = 25 * 1024 * 1024
    /// Of a PDF.
    nonisolated static let largestDocument = 25 * 1024 * 1024
    nonisolated static let largestModel = 15 * 1024 * 1024
    nonisolated static let largestPage = 4 * 1024 * 1024
    nonisolated static let largestDrawing = 2 * 1024 * 1024
    /// All that is read of a text, a table or a diff, however long it is.
    nonisolated static let beginning = 32 * 1024

    /// A preview with the version it was made of; without one, its maker found nothing to draw.
    private final class Held {
        let preview: Preview?
        let version: FileVersion?
        /// Of the bytes it was made of, when their server named no version.
        let digest: SHA256.Digest?

        init(_ preview: Preview?, version: FileVersion?, digest: SHA256.Digest? = nil) {
            self.preview = preview
            self.version = version
            self.digest = digest
        }
    }

    private static let cache = {
        let cache = NSCache<NSString, Held>()
        cache.countLimit = 60
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func removeAll() { cache.removeAllObjects() }

    private static func key(_ file: ArtifactFile, _ loader: ArtifactLoader, _ pixels: CGFloat) -> NSString {
        [loader.origin, file.path, String(Int(pixels)), theme(for: file.kind)?.rawValue ?? ""].joined(separator: "\u{1}") as NSString
    }

    /// The preview last shown of `file`, while it is read again.
    static func last(_ file: ArtifactFile, from loader: ArtifactLoader, pixels: CGFloat) -> Preview? {
        cache.object(forKey: key(file, loader, pixels))?.preview
    }

    /// The preview of `file` as it is now, `pixels` on its long side, `scale` of them to a point; nil
    /// for a kind without any, and for a file with nothing to draw. Throws a `Trouble`, or that it was
    /// cancelled.
    static func preview(of file: ArtifactFile, from loader: ArtifactLoader, pixels: CGFloat, scale: CGFloat = 1) async throws -> Preview? {
        guard let make = maker(for: file.kind) else { return nil }
        let key = key(file, loader, pixels)
        do {
            let canvas = Canvas(pixels: pixels, scale: scale, theme: ThemeRuntimeState.currentThemeID())
            let made = try await make(file, loader, canvas, cache.object(forKey: key))
            let cost = made.preview.map { $0.image.size.width * $0.image.size.height * $0.image.scale * $0.image.scale * 4 }
            cache.setObject(made, forKey: key, cost: Int(cost ?? 0))
            return made.preview
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            cache.removeObject(forKey: key)
            throw (error as? Trouble) ?? Trouble(error)
        }
    }

    // MARK: Reading

    /// All of a file that is at most `limit` large.
    private static func whole(_ file: ArtifactFile, _ loader: ArtifactLoader, _ held: Held?, limit: Int) async throws -> FileRead {
        // Whoever named it may not have said how large it is.
        let size = file.size > 0 ? Int64(file.size) : try await loader.media(file).loadFileHead().byteCount ?? .max
        guard size <= limit else { throw Trouble.tooLarge }
        let read = try await loader.read(file, held?.version)
        // It may have grown since it was named.
        guard read.data.map({ $0.count <= limit }) ?? true else { throw Trouble.tooLarge }
        return read
    }

    /// A text's first `beginning` bytes, or all of a shorter one.
    private static func start(of file: ArtifactFile, _ loader: ArtifactLoader, _ held: Held?) async throws -> FileRead {
        guard file.size == 0 || file.size > beginning else { return try await loader.read(file, held?.version) }
        return try await loader.media(file).loadBeginning(beginning, holding: held?.version)
    }

    /// The preview `draw` makes of what was read, or the one held of the same version.
    private static func made(
        _ read: FileRead, _ held: Held?, _ draw: @MainActor (Data) async throws -> UIImage?
    ) async throws -> Held {
        switch read {
        case .notModified:
            guard let held else { throw Trouble.failed }
            return held
        case .modified(let data, let version):
            let digest = version == nil ? await digest(of: data) : nil
            if let held, let digest, held.digest == digest { return held }
            let image = data.isEmpty ? nil : try await draw(data)
            // One given up half way is not one with nothing to draw.
            try Task.checkCancellation()
            return Held(image.map { Preview(image: $0) }, version: version, digest: digest)
        }
    }

    @concurrent
    nonisolated private static func digest(of data: Data) async -> SHA256.Digest { SHA256.hash(data: data) }

    // MARK: Pictures

    private static func picture(_ file: ArtifactFile, _ loader: ArtifactLoader, _ canvas: Canvas, _ held: Held?) async throws -> Held {
        try await made(whole(file, loader, held, limit: largestPicture), held) { data in
            guard let image = await decode(data, pixels: canvas.pixels) else { throw Trouble.failed }
            return image
        }
    }

    @concurrent
    nonisolated private static func decode(_ data: Data, pixels: CGFloat) async -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(pixels.rounded())),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    // MARK: Clips

    private static func clip(_ file: ArtifactFile, _ loader: ArtifactLoader, _ canvas: Canvas, _ held: Held?) async throws -> Held {
        let source = try await loader.media(file)
        let size = CGSize(width: canvas.pixels, height: canvas.pixels)
        guard let image = await InlineVideoStillFrameStore.shared.image(for: source, maxPixelSize: size) else {
            // The store says only that there is none; the server says why.
            _ = try await source.loadFileHead()
            throw Trouble.failed
        }
        // The same frame is of the same version, whose length is known.
        if let held, held.preview?.image === image { return held }
        return Held(Preview(image: image, length: await InlineVideoStillFrameGenerator.length(of: source)), version: nil)
    }

    // MARK: Documents, tables, diffs

    /// A PDF by its first page, a text by its first lines; an office document has neither here.
    private static func document(_ file: ArtifactFile, _ loader: ArtifactLoader, _ canvas: Canvas, _ held: Held?) async throws -> Held {
        if FileKind.detect(from: file.name) == .pdf {
            return try await made(whole(file, loader, held, limit: largestDocument), held) {
                try await ArtifactStills.pdfPage($0, pixels: canvas.pixels)
            }
        }
        if ArtifactStills.isOfficeDocument(file.name) { return Held(nil, version: nil) }
        return try await written(file, loader, held) { await canvas.text.document($0, name: file.name) }
    }

    private static func table(_ file: ArtifactFile, _ loader: ArtifactLoader, _ canvas: Canvas, _ held: Held?) async throws -> Held {
        try await written(file, loader, held) { await canvas.text.table($0, name: file.name) }
    }

    private static func diff(_ file: ArtifactFile, _ loader: ArtifactLoader, _ canvas: Canvas, _ held: Held?) async throws -> Held {
        try await written(file, loader, held) { await canvas.text.diff($0, name: file.name) }
    }

    /// A preview of a text's beginning.
    private static func written(
        _ file: ArtifactFile, _ loader: ArtifactLoader, _ held: Held?, _ draw: @MainActor (String) async -> UIImage?
    ) async throws -> Held {
        try await made(start(of: file, loader, held), held) { data in
            guard let text = ArtifactTextDrawing.text(data, isCut: data.count >= beginning) else { return nil }
            return await draw(text)
        }
    }

    // MARK: Pages, drawings, models

    private static func page(_ file: ArtifactFile, _ loader: ArtifactLoader, _ canvas: Canvas, _ held: Held?) async throws -> Held {
        try await made(whole(file, loader, held, limit: largestPage), held) { data in
            try await ArtifactStills.page(String(decoding: data, as: UTF8.self), name: file.name, side: canvas.side, theme: canvas.theme)
        }
    }

    private static func drawing(_ file: ArtifactFile, _ loader: ArtifactLoader, _ canvas: Canvas, _ held: Held?) async throws -> Held {
        try await made(whole(file, loader, held, limit: largestDrawing), held) {
            try await ArtifactStills.drawing($0, side: canvas.side, theme: canvas.theme)
        }
    }

    private static func model(_ file: ArtifactFile, _ loader: ArtifactLoader, _ canvas: Canvas, _ held: Held?) async throws -> Held {
        try await made(whole(file, loader, held, limit: largestModel), held) {
            try await ArtifactStills.model($0, name: file.name, pixels: Int(canvas.pixels))
        }
    }
}

extension MarkdownResourceAccess {
    /// The files a chat's words link to, read as those links are.
    var artifacts: ArtifactLoader {
        ArtifactLoader(
            origin: [identity.serverID, identity.sessionID].map { $0 ?? "" }.joined(separator: "\u{1}"),
            read: { file, held in
                if file.isHostFile {
                    guard let fetchHostFile else { throw ArtifactPreviews.Trouble.failed }
                    return try await fetchHostFile(file.path, held)
                }
                guard let fetchWorkspaceFile, let workspace = identity.workspaceID else { throw ArtifactPreviews.Trouble.failed }
                return try await fetchWorkspaceFile(workspace, file.path, held)
            },
            media: { file in
                guard let makeMarkdownVideoSource else { throw ArtifactPreviews.Trouble.failed }
                return try await makeMarkdownVideoSource(MarkdownVideoEmbed(reference: ResourceReference(
                    target: file.path,
                    sourceServerID: identity.serverID,
                    workspaceID: identity.workspaceID,
                    sourceSessionID: identity.sessionID,
                    fileCandidatePath: file.path,
                    kind: file.isHostFile ? .hostFile : .workspaceFile
                )))
            }
        )
    }
}
