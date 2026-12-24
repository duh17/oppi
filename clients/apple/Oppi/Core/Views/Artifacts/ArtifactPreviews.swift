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

    private typealias Maker = @MainActor (ArtifactFile, ArtifactLoader, _ pixels: CGFloat, _ held: Held?) async throws -> Held

    /// THE place where a kind of file gets its preview. One without any is drawn as its sign, name,
    /// type and size.
    private static func maker(for kind: ArtifactFile.Kind) -> Maker? {
        switch kind {
        case .picture: picture
        case .clip: clip
        case .drawing, .sound, .page, .document, .diff, .file: nil
        }
    }

    static func hasPreview(_ kind: ArtifactFile.Kind) -> Bool { maker(for: kind) != nil }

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

    /// A picture is read whole before it is made small; a larger one is opened on purpose.
    static let largestPicture = 25 * 1024 * 1024

    /// A preview with the version it was made of.
    private final class Held {
        let preview: Preview
        let version: FileVersion?

        init(_ preview: Preview, version: FileVersion?) {
            self.preview = preview
            self.version = version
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
        [loader.origin, file.path, String(Int(pixels))].joined(separator: "\u{1}") as NSString
    }

    /// The preview last shown of `file`, while it is read again.
    static func last(_ file: ArtifactFile, from loader: ArtifactLoader, pixels: CGFloat) -> Preview? {
        cache.object(forKey: key(file, loader, pixels))?.preview
    }

    /// The preview of `file` as it is now, `pixels` on its long side; nil for a kind without any.
    /// Throws a `Trouble`, or that it was cancelled.
    static func preview(of file: ArtifactFile, from loader: ArtifactLoader, pixels: CGFloat) async throws -> Preview? {
        guard let make = maker(for: file.kind) else { return nil }
        let key = key(file, loader, pixels)
        do {
            let made = try await make(file, loader, pixels, cache.object(forKey: key))
            let image = made.preview.image
            cache.setObject(made, forKey: key, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
            return made.preview
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            cache.removeObject(forKey: key)
            throw (error as? Trouble) ?? Trouble(error)
        }
    }

    // MARK: Pictures

    private static func picture(_ file: ArtifactFile, _ loader: ArtifactLoader, _ pixels: CGFloat, _ held: Held?) async throws -> Held {
        guard file.size <= largestPicture else { throw Trouble.tooLarge }
        switch try await loader.read(file, held?.version) {
        case .notModified:
            guard let held else { throw Trouble.failed }
            return held
        case .modified(let data, let version):
            guard let image = await decode(data, pixels: pixels) else { throw Trouble.failed }
            return Held(Preview(image: image), version: version)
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

    private static func clip(_ file: ArtifactFile, _ loader: ArtifactLoader, _ pixels: CGFloat, _ held: Held?) async throws -> Held {
        let source = try await loader.media(file)
        let size = CGSize(width: pixels, height: pixels)
        guard let image = await InlineVideoStillFrameStore.shared.image(for: source, maxPixelSize: size) else {
            // The store says only that there is none; the server says why.
            _ = try await source.loadFileHead()
            throw Trouble.failed
        }
        // The same frame is of the same version, whose length is known.
        if let held, held.preview.image === image { return held }
        return Held(Preview(image: image, length: await InlineVideoStillFrameGenerator.length(of: source)), version: nil)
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
