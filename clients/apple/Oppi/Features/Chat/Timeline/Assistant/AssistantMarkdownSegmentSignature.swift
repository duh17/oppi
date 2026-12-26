import Foundation

/// What an applied set of segments was built against: a change rebuilds every view
/// (`AssistantMarkdownSegmentApplier`).
struct SegmentRenderContext: Equatable {
    let themeID: ThemeID
    let serverID: String?
    let workspaceID: String?
    let sessionID: String?
    let serverBaseURL: URL?
    let sourceDirectory: String?
    let worktreeId: String?

    init(_ config: AssistantMarkdownContentView.Configuration) {
        themeID = config.themeID
        let identity = config.resourceAccess.identity
        serverID = identity.serverID
        workspaceID = identity.workspaceID
        sessionID = identity.sessionID
        serverBaseURL = identity.serverBaseURL
        sourceDirectory = config.sourceDirectory
        worktreeId = identity.worktreeId
    }
}

/// A segment's shape, as the applier compares it: equal signatures update their views in
/// place, a different one rebuilds from there.
enum SegmentSignature: Equatable {
    case text
    case codeBlock
    case table
    case thematicBreak
    case image(url: URL, size: MarkdownEmbedSize?)
    case video(reference: ResourceReference)
    case audio(reference: ResourceReference)
    case usdz(reference: ResourceReference)
    case liveStream(MarkdownStreamEmbed)
    case page(MarkdownPageEmbed)
    case mermaidDiagram
    case geoJSONMap
    case vegaLiteChart
    case dataTable
    case layout
    case latexBlock

    /// Streaming tail whose rendered content can change when a later block appears.
    var isMutableStreamingTail: Bool {
        switch self {
        case .text, .codeBlock, .mermaidDiagram, .geoJSONMap, .vegaLiteChart, .dataTable, .layout, .latexBlock:
            true
        case .table, .thematicBreak, .image, .video, .audio, .usdz, .liveStream, .page:
            false
        }
    }

    init(_ segment: FlatSegment) {
        switch segment {
        case .text:
            self = .text
        case .codeBlock:
            self = .codeBlock
        case .table:
            self = .table
        case .thematicBreak:
            self = .thematicBreak
        case .image(_, let url, let size):
            self = .image(url: url, size: size)
        case .video(let embed):
            self = .video(reference: embed.reference)
        case .audio(let embed):
            self = .audio(reference: embed.reference)
        case .usdz(let embed):
            self = .usdz(reference: embed.reference)
        case .liveStream(let embed):
            self = .liveStream(embed)
        case .page(let embed):
            self = .page(embed)
        case .mermaidDiagram:
            self = .mermaidDiagram
        case .geoJSONMap:
            self = .geoJSONMap
        case .vegaLiteChart:
            self = .vegaLiteChart
        case .dataTable:
            self = .dataTable
        case .layout:
            self = .layout
        case .latexBlock:
            self = .latexBlock
        }
    }
}
