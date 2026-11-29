import CoreGraphics
import UIKit

/// The image and PDF export of a Markdown (or Org) document: its page view,
/// its snapshot, and the blocks the export loads before either one.
///
/// The export builds its own `AssistantMarkdownContentView` and captures it in
/// the same turn (`.export` mode draws each block where it is applied). Charts
/// and `src=` tables load asynchronously and maps have no tiles off screen, so
/// every one of them is prepared first (`MarkdownExportPreparation`): the
/// capture then draws charts, tables and map stills that are already there
/// instead of "Loading chart…" and an empty map box.
///
/// The knobs it uses (`textLayoutWidth`, `exportPadding`, `imageScale`,
/// `exportImageFormat`, `maxImageHeight`, `currentBackgroundColor`) are
/// `FileShareService`'s Export Configuration, so image and PDF exports stay one
/// page size and one background.
extension FileShareService {
    /// The width of the export's "page": the layout width less its padding.
    static var markdownExportContentWidth: CGFloat {
        textLayoutWidth - exportPadding * 2
    }

    /// The view an image or PDF export captures. It reads its charts' and
    /// tables' files through the export's reads of `resourceAccess` — the access
    /// the document's reader has (`exportReads`) — and keeps no media providers:
    /// a video, audio strip or 3D scene is the deterministic static card in an
    /// export, whatever its reader shows.
    static func makeMarkdownExportView(
        _ source: String,
        sourceFilePath: String? = nil,
        resourceAccess: MarkdownResourceAccess = .empty
    ) -> AssistantMarkdownContentView {
        let view = AssistantMarkdownContentView()
        view.backgroundColor = currentBackgroundColor
        // Commit video geometry at the snapshot content width so the static
        // card keeps 16:9 instead of a 320pt fallback stretched page-wide.
        view.bounds = CGRect(x: 0, y: 0, width: markdownExportContentWidth, height: 1)
        view.apply(configuration: .make(
            content: source,
            isStreaming: false,
            themeID: ThemeRuntimeState.currentThemeID(),
            textSelectionEnabled: false,
            resourceAccess: exportReads(resourceAccess),
            sourceFilePath: sourceFilePath,
            renderingMode: .export
        ))
        return view
    }

    /// The image an image export shares for `document`.
    static func markdownExportImage(
        document: String,
        sourceFilePath: String?,
        resourceAccess: MarkdownResourceAccess
    ) async -> UIImage {
        await MarkdownExportPreparation.prepare(
            document: document,
            resourceAccess: resourceAccess,
            sourceFilePath: sourceFilePath,
            width: markdownExportContentWidth,
            scale: imageScale,
            background: currentBackgroundColor
        )
        return snapshotView(
            makeMarkdownExportView(document, sourceFilePath: sourceFilePath, resourceAccess: resourceAccess),
            width: textLayoutWidth,
            padding: exportPadding,
            backgroundColor: currentBackgroundColor
        )
    }

    /// The PDF an export shares for an Org document: the same page, drawn as an
    /// image (`DocumentRenderPipeline.orgToMarkdown` first, as its reader does).
    static func orgExportImage(
        org: String,
        documentPath: String?,
        resourceAccess: MarkdownResourceAccess
    ) async -> UIImage {
        await markdownExportImage(
            document: DocumentRenderPipeline.orgToMarkdown(org, documentPath: documentPath),
            sourceFilePath: documentPath,
            resourceAccess: resourceAccess
        )
    }

    /// The PDF an export shares for `document`: its page image, in one PDF page
    /// of the same size.
    static func markdownExportPDF(
        document: String,
        sourceFilePath: String?,
        resourceAccess: MarkdownResourceAccess
    ) async -> Data {
        let image = await markdownExportImage(
            document: document,
            sourceFilePath: sourceFilePath,
            resourceAccess: resourceAccess
        )
        // If the page has no size, the export has nothing to embed.
        guard image.size.width > 10, image.size.height > 10 else { return Data() }
        return embedImageInPDF(image)
    }

    /// The export's reads: the document's own files, asked for with credential
    /// files left out (`APIClient.excludesCredentialFiles`), and every media
    /// provider left out. A chart's `data.url` and a `src=` table read where the
    /// document's links read, but a key, token, or env file comes back as the
    /// server's refusal, which the block's card shows in its place; what these
    /// reads load is cached under their own identity, so nothing the reader drew
    /// from such a file reaches the export. A video, audio strip or 3D scene
    /// stays the still card an export draws instead of stopping to load media
    /// it cannot show.
    static func exportReads(_ access: MarkdownResourceAccess) -> MarkdownResourceAccess {
        func leavingCredentialsOut<Read>(_ read: () async throws -> Read) async throws -> Read {
            try await APIClient.$excludesCredentialFiles.withValue(true) { try await read() }
        }
        return MarkdownResourceAccess(
            identity: access.identity.excludingCredentialFiles(),
            fetchWorkspaceFile: access.fetchWorkspaceFile.map { fetch in
                { workspaceID, path, held in try await leavingCredentialsOut { try await fetch(workspaceID, path, held) } }
            },
            fetchSessionFile: access.fetchSessionFile.map { fetch in
                { workspaceID, sessionID, path, held in
                    try await leavingCredentialsOut { try await fetch(workspaceID, sessionID, path, held) }
                }
            },
            fetchHostFile: access.fetchHostFile.map { fetch in
                { path, held in try await leavingCredentialsOut { try await fetch(path, held) } }
            },
            // A source's rows are not a file: the export draws what the document reads.
            fetchSource: access.fetchSource
        )
    }

    /// Snapshot a view at the given width with padding: a page of
    /// `width` points, its content laid out offscreen at `width - padding * 2`.
    ///
    /// Used for markdown/org exports, which layout correctly offscreen. Code and
    /// JSON use attributed string drawing instead (see `renderCodeToImage`).
    private static func snapshotView(
        _ view: UIView,
        width: CGFloat,
        padding: CGFloat,
        backgroundColor: UIColor
    ) -> UIImage {
        let contentWidth = width - padding * 2

        view.translatesAutoresizingMaskIntoConstraints = false
        let hostView = UIView(frame: CGRect(x: 0, y: 0, width: contentWidth, height: 10000))
        hostView.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: hostView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
            view.topAnchor.constraint(equalTo: hostView.topAnchor),
        ])
        hostView.layoutIfNeeded()

        let contentHeight = view.bounds.height
        guard contentHeight > 0 else { return placeholderImage() }

        let clampedHeight = min(contentHeight, maxImageHeight)

        let imageSize = CGSize(
            width: width,
            height: clampedHeight + padding * 2
        )

        let renderer = UIGraphicsImageRenderer(size: imageSize, format: exportImageFormat)
        return renderer.image { ctx in
            backgroundColor.setFill()
            ctx.fill(CGRect(origin: .zero, size: imageSize))
            ctx.cgContext.translateBy(x: padding, y: padding)
            view.layer.render(in: ctx.cgContext)
        }
    }
}
