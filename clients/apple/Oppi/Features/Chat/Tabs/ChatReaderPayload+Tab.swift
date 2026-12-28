import UIKit

/// A reader as a tab: a file by its own name, else the row it was opened from, else the kind of what it shows.
extension ChatReaderPayload {
    var tabTitle: String {
        fileName ?? source?.name.trimmedNonEmpty ?? kindName
    }

    var tabImage: UIImage {
        if fileName != nil { return .icon(.fileDocument) }
        return source?.picture ?? kindImage
    }

    private var fileName: String? {
        guard case .document(let content, _) = kind, let path = content.filePath, !path.isEmpty else { return nil }
        return path.lastPathComponentForDisplay
    }

    private var kindName: String {
        switch kind {
        case .document(let content, _): content.tabKindName
        case .image, .imageData: String(localized: "Image")
        case .video: String(localized: "Video")
        case .audioLyrics(let audio): audio.title.trimmedNonEmpty ?? String(localized: "Audio")
        case .nowPlaying: String(localized: "Now Playing")
        case .extensionNative(let surface): surface.title.trimmedNonEmpty ?? String(localized: "Panel")
        }
    }

    private var kindImage: UIImage {
        switch kind {
        case .document(let content, _): content.tabKindImage
        case .image, .imageData: .chatIcon(.fileImage)
        case .video: .chatIcon(.fileVideo)
        case .audioLyrics, .nowPlaying: .chatIcon(.fileAudio)
        case .extensionNative: .chatIcon(.entityPlugin)
        }
    }
}

private extension FullScreenCodeContent {
    var tabKindName: String {
        switch self {
        case .thinking: String(localized: "Thinking")
        case .diff: String(localized: "Diff")
        case .terminal: String(localized: "Output")
        case .code(_, let language, _, _): language?.trimmedNonEmpty ?? String(localized: "Code")
        case .notebook, .liveSource: String(localized: "Code")
        case .plainText, .markdown, .orgMode: String(localized: "Text")
        case .html: String(localized: "Page")
        case .latex: String(localized: "Formula")
        case .mermaid, .graphviz: String(localized: "Diagram")
        case .vegaLite(let chart): chart.title?.trimmedNonEmpty ?? String(localized: "Chart")
        case .markdownTable: String(localized: "Table")
        case .document(let family): family.tabKindName
        case .book: String(localized: "Book")
        }
    }

    var tabKindImage: UIImage {
        switch self {
        case .thinking: .chatIcon(.statusThinking)
        case .diff: .chatIcon(.toolDiff)
        case .terminal: .chatIcon(.toolShell)
        case .code, .notebook, .liveSource, .html: .chatIcon(.fileCode)
        case .markdownTable, .document: .chatIcon(.fileData)
        case .plainText, .markdown, .orgMode, .latex, .mermaid, .graphviz, .vegaLite, .book: .icon(.fileDocument)
        }
    }
}

private extension DocumentFamily {
    var tabKindName: String { kindName == GeoContentRenderer.kindName ? String(localized: "Map") : String(localized: "Table") }
}
