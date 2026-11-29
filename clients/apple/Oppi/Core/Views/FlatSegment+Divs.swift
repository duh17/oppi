import Foundation

extension FlatSegment {
    /// What a div's classes ask of the blocks inside it: `.stats` draws its
    /// tables as headline stats, `.live` has its embedded tables and maps ask
    /// their source again as the answer ages. `start` is the first segment
    /// inside the div.
    struct DivClasses {
        let start: Int
        let stats: Bool
        let live: Bool

        /// Nil for a div with neither class: its blocks flow on untouched.
        init?(_ fence: MarkdownDivFence, start: Int) {
            guard fence.isStats || fence.isLive else { return nil }
            self.start = start
            stats = fence.isStats
            live = fence.isLive
        }
    }

    /// `segments` with those of `div` drawn as its classes ask. In a stats div
    /// an embedded table (a file's or a source's) and a ` ```csv ` fence become
    /// stats, whether or not a chart links the fence; in a live div an embedded
    /// table or map is marked live. Every other block draws as it would outside
    /// it. A div inside a layout cell is a plain div: its blocks are that cell's own.
    static func applying(_ div: DivClasses, to segments: [Self]) -> [Self] {
        var segments = segments
        for index in segments.indices where index >= div.start {
            if div.stats {
                switch segments[index] {
                case .dataTable(let data):
                    segments[index] = .dataTable(data.asStats)
                case .codeBlock(let language?, let code):
                    if let kind = MarkdownDataKind(rawValue: MarkdownFence.language(language)), kind.isTable {
                        segments[index] = .dataTable(.statsFence(kind, code: code))
                    }
                default:
                    break
                }
            }
            guard div.live else { continue }
            switch segments[index] {
            case .dataTable(let data): segments[index] = .dataTable(data.asLive)
            case .geoJSONMap(let data): segments[index] = .geoJSONMap(data.asLive)
            default: continue
            }
        }
        return segments
    }
}
