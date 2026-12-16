import Foundation

/// How one `FormatFamily` renders. Each family has one conformance, and
/// `RendererRegistry` is the only place that maps a family to it; a
/// conformance tells its family's formats apart by `ContentFormat.id`
/// (`FileKindTable.swift`, where a document's embeds read the same family).
///
/// Every hook is static and takes the source it renders: the file viewer
/// reads a file through the `FileRenderer` its family names, or shows its
/// text in the reader as `readerContent`; Share sends `shareableContent`;
/// a tool's read or write of the file expands to `toolContent`. Tables and
/// maps also render natively through `NativeDocumentRenderer`.
protocol ContentRenderer {
    /// The renderer the file viewer reads a file of `format` with; nil when
    /// the viewer reads it as text and shows `readerContent`.
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)?
    /// What the reader shows for `text` read from a file of `format`.
    /// `resourceAccess` is where a document's links, images, media and chart
    /// data are read.
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent
    /// What Share and export send for `text` read from a file of `format`,
    /// named `fileName`. `resourceAccess` is where a document's charts and
    /// tables read their files in an export.
    static func shareableContent(
        text: String,
        filePath: String?,
        fileName: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FileShareService.ShareableContent
    /// The expanded tool row for a tool's read or write of a file of `format`.
    static func toolContent(
        _ file: ToolContentDescriptor.File,
        format: ContentFormat
    ) -> ToolPresentationBuilder.ToolExpandedContent
}

extension ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { nil }

    /// Text of a format the app does not read as text shows as plain text.
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        .plainText(content: text, filePath: filePath)
    }

    static func shareableContent(
        text: String,
        filePath: String?,
        fileName: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FileShareService.ShareableContent {
        .plainText(text, fileName: fileName)
    }

    /// A file the row has no rendered view for lists its text as code.
    static func toolContent(
        _ file: ToolContentDescriptor.File,
        format: ContentFormat
    ) -> ToolPresentationBuilder.ToolExpandedContent {
        .code(text: file.text, language: file.language, startLine: file.startLine ?? 1, filePath: file.filePath)
    }
}

/// The one map from a family to its renderer. A new family is a compile
/// error here until it has one.
enum RendererRegistry {
    static func renderer(for family: FormatFamily) -> any ContentRenderer.Type {
        switch family {
        case .document: DocumentContentRenderer.self
        case .diagram: DiagramContentRenderer.self
        case .html: HTMLContentRenderer.self
        case .table: TableContentRenderer.self
        case .geo: GeoContentRenderer.self
        case .image: ImageContentRenderer.self
        case .audio: AudioContentRenderer.self
        case .video: VideoContentRenderer.self
        case .model3d: Model3DContentRenderer.self
        case .text: TextContentRenderer.self
        case .binary: BinaryContentRenderer.self
        }
    }

    /// The renderer the file viewer reads a file of `format` with; nil when
    /// it reads the file as text.
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? {
        renderer(for: format.family).fileRenderer(for: format)
    }
}

/// Source code, structured data and plain text: highlighted where the kind
/// names a language.
enum TextContentRenderer: ContentRenderer {
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        if format.kind == .json {
            return .code(content: text, language: "json", filePath: filePath, startLine: 1)
        }
        if let language = format.kind.codeLanguage {
            return .code(content: text, language: language.displayName, filePath: filePath, startLine: 1)
        }
        return .plainText(content: text, filePath: filePath)
    }

    static func shareableContent(
        text: String,
        filePath: String?,
        fileName: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FileShareService.ShareableContent {
        if format.kind == .json {
            return .json(text, fileName: fileName)
        }
        if let language = format.kind.codeLanguage {
            return .code(text, language: language.displayName, fileName: fileName)
        }
        return .plainText(text, fileName: fileName)
    }
}

/// Markdown, Org and LaTeX in the reader; PDF and EPUB through their own
/// file renderers.
enum DocumentContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? {
        switch format.id {
        case .pdf: PDFFileRenderer.self
        case .epub: BookFileRenderer.self
        default: nil
        }
    }

    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        switch format.id {
        case .markdown, .mdx:
            .markdown(content: text, filePath: filePath, resourceAccess: resourceAccess)
        case .org:
            .orgMode(content: text, filePath: filePath, resourceAccess: resourceAccess)
        case .latex:
            .latex(content: text, filePath: filePath)
        default:
            .plainText(content: text, filePath: filePath)
        }
    }

    static func shareableContent(
        text: String,
        filePath: String?,
        fileName: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FileShareService.ShareableContent {
        switch format.id {
        case .markdown, .mdx:
            .markdown(text, fileName: fileName, sourceFilePath: filePath, resourceAccess: resourceAccess)
        case .org:
            .orgMode(text, fileName: fileName, documentPath: filePath, resourceAccess: resourceAccess)
        case .latex:
            .latex(text, fileName: fileName)
        default:
            .plainText(text, fileName: fileName)
        }
    }

    /// Markdown renders in the row, and Org as the Markdown it converts to;
    /// LaTeX, PDF and EPUB list as code.
    static func toolContent(
        _ file: ToolContentDescriptor.File,
        format: ContentFormat
    ) -> ToolPresentationBuilder.ToolExpandedContent {
        switch format.id {
        case .markdown, .mdx:
            .markdown(text: file.text, filePath: file.filePath)
        case .org:
            .markdown(
                text: DocumentRenderPipeline.orgToMarkdown(file.text, documentPath: file.filePath),
                filePath: file.filePath
            )
        default:
            .code(text: file.text, language: file.language, startLine: file.startLine ?? 1, filePath: file.filePath)
        }
    }
}

/// Mermaid and Graphviz sources.
enum DiagramContentRenderer: ContentRenderer {
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        switch format.id {
        case .mermaid: .mermaid(content: text, filePath: filePath)
        case .graphviz: .graphviz(content: text, filePath: filePath)
        default: .plainText(content: text, filePath: filePath)
        }
    }

    static func shareableContent(
        text: String,
        filePath: String?,
        fileName: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FileShareService.ShareableContent {
        switch format.id {
        case .mermaid: .mermaid(text, fileName: fileName)
        case .graphviz: .code(text, language: "dot", fileName: fileName)
        default: .plainText(text, fileName: fileName)
        }
    }
}

enum HTMLContentRenderer: ContentRenderer {
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        .html(content: text, filePath: filePath)
    }

    static func shareableContent(
        text: String,
        filePath: String?,
        fileName: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FileShareService.ShareableContent {
        .html(text, fileName: fileName)
    }
}

/// Images, audio and video play in the tool row from the read's attachments.
private func mediaToolContent(
    _ file: ToolContentDescriptor.File,
    format: ContentFormat
) -> ToolPresentationBuilder.ToolExpandedContent {
    .readMedia(
        output: file.text,
        filePath: file.filePath,
        startLine: file.startLine ?? 1,
        attachments: file.attachments,
        fileKind: format.kind
    )
}

enum ImageContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { ImageFileRenderer.self }

    static func toolContent(
        _ file: ToolContentDescriptor.File,
        format: ContentFormat
    ) -> ToolPresentationBuilder.ToolExpandedContent {
        mediaToolContent(file, format: format)
    }
}

enum AudioContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { AudioFileRenderer.self }

    static func toolContent(
        _ file: ToolContentDescriptor.File,
        format: ContentFormat
    ) -> ToolPresentationBuilder.ToolExpandedContent {
        mediaToolContent(file, format: format)
    }
}

enum VideoContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { VideoFileRenderer.self }

    static func toolContent(
        _ file: ToolContentDescriptor.File,
        format: ContentFormat
    ) -> ToolPresentationBuilder.ToolExpandedContent {
        mediaToolContent(file, format: format)
    }
}

enum Model3DContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { USDZFileRenderer.self }
}

enum BinaryContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { BinaryFileRenderer.self }
}
