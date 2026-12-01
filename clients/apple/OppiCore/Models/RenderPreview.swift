import Foundation

/// What a device that drew a render preview sends back with its pages
/// (`protocol/render-preview.json`, section `deviceReport`): who drew it and
/// how, each page's size, and each block's outcome and place in the pages.
/// The Markdown export builds it (`FileShareService.markdownExportPages`).
///
/// Points throughout: a page's pixels are its size times `renderer.scale`.
struct RenderPreviewDeviceReport: Codable, Equatable, Sendable {
    /// The shape's version.
    var v = 1
    var renderer: Renderer
    /// The pages drawn, in order; at most the page limit the drawing was given.
    var pages: [Page]
    /// The blocks a report names, in document order, layout cells included.
    var blocks: [Block]

    struct Renderer: Codable, Equatable, Sendable {
        var idiom: Idiom
        /// The surface the request asked to be drawn as.
        var surface: Surface
        /// The window width the request asked for.
        var window: Double
        /// The width the document was laid out at: the window less the
        /// surface's own insets.
        var contentWidth: Double
        var scale: Double
        /// The app's theme (`ThemeID.rawValue`): it draws in the theme it shows.
        var theme: String
        /// The app's Dynamic Type size (`L`, `AX2`), with its message text
        /// scale when that is not 100% (`L 110%`).
        var textSize: String
        /// `<version> (<build>)`.
        var build: String
    }

    enum Idiom: String, Codable, Sendable {
        case phone
        case pad
        case mac
    }

    enum Surface: String, Codable, Sendable {
        /// A reply in the chat column.
        case chat
        /// A plugin page's Markdown row.
        case page
    }

    struct Page: Codable, Equatable, Sendable {
        /// 1-based.
        var n: Int
        var width: Double
        var height: Double
    }

    struct Block: Codable, Equatable, Sendable {
        var kind: Kind
        var outcome: Outcome
        /// The card's own text for `card`; why a chart is not native for
        /// `engine`, when the app knows. Absent otherwise.
        var reason: String?
        /// Rows the block drew, when it has rows.
        var rows: Int?
        /// The 1-based page the block's top falls on. A block past the page
        /// limit names the page it would be on, so it is greater than
        /// `pages.count`.
        var page: Int
        /// `[x, y, width, height]` in that page's points.
        var frame: [Double]
    }

    enum Kind: String, Codable, Sendable {
        /// A Vega-Lite fence.
        case chart
        /// A csv or tsv fence or embed.
        case table
        /// A geojson or topojson fence or embed.
        case map
        /// Rows drawn as stats (`::: {.stats}`).
        case stats
        /// A Mermaid block, its chart kinds (`pie`, `xychart`) included: the
        /// report pairs charts with the checker's Vega-Lite ones by order.
        case diagram
        /// A LaTeX block.
        case math
        /// A standalone image.
        case image
    }

    enum Outcome: String, Codable, Sendable {
        /// A Vega-Lite chart in the native subset.
        case native
        /// A Vega-Lite chart the Vega engine drew.
        case engine
        /// Every block other than a Vega-Lite chart, drawn.
        case drawn
        /// The block's card (or its stand-in) in place of what it would draw.
        case card
    }
}
