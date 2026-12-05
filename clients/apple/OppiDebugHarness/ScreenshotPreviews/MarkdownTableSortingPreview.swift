#if DEBUG
import UIKit

// MARK: - Markdown Table Sorting Preview

/// `SCREENSHOT_SCREEN=markdown-table-sorting`: one assistant message whose tables
/// exercise what a header sorts by — a size, a duration, a date written as a
/// month name, a version, a percentage, a tick, and words — then a table shaped
/// like a health page, where every row is a different measure and no column has
/// an order that means anything, so none of its headers sorts or shows an arrow.
///
/// The values are invented. `OPPI_UI_VALIDATE_TAPS` drives the first table's
/// header buttons: by default that is the tool table (`markdown.table.header.1`
/// for Size, `.2` for Duration); with `SCREENSHOT_TABLE_PAGE=versions` it is the
/// version table (`.0` for Version, `.1` for Coverage), so a capture can show
/// 1.10 sorting after 1.9.
final class MarkdownTableSortingPreviewController: PreviewRootController {
    init(root: AppRootEnvironment) {
        super.init(
            root: root,
            themeStore: root.themeStore,
            content: MarkdownMessageContentController(
                message: Self.message,
                scrollIdentifier: "markdownTableSorting.scroll"
            )
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static var message: String {
        let versions = ProcessInfo.processInfo.environment["SCREENSHOT_TABLE_PAGE"] == "versions"
        let toolTable = """
        | Tool | Size | Duration | Started | Done |
        | --- | --- | --- | --- | --- |
        | Rain gauge | 1.2 MB | 4:59 | Nov 30 | ✓ |
        | Dock light | 512 KB | 1:02:03 | Dec 1, 2026 | ✗ |
        | Bus count | 3.4 GiB | 45 s | 30 Nov 2026 | ✓ |
        | Lamp test | 48 MB | 250 ms | Nov 24 | ✓ |
        | Toolbox | 1.05 GB | 2 min | Dec 5, 2026 | ✗ |
        """
        let versionTable = """
        | Version | Coverage | Owner |
        | --- | --- | --- |
        | 1.9 | 99.95% | Ana |
        | 1.10 | 87% | Bo |
        | 2.0.1 | 100% | Cy |
        | 1.2.3-rc1 | 42.5% | Dee |
        | 0.9 | — | Eli |
        """
        let measureTable = """
        | Measure | Latest | 7 d | 30 d | 90 d | 1 yr | Normal |
        | --- | --- | --- | --- | --- | --- | --- |
        | Start time (mean) | 03:45 (Nov 30) | 02:35 | 00:38 | 00:25 | 00:10 | 23:15–01:25 |
        | Lap pace (min/mi) | 4:11 (Nov 30) | 4:59 | 5:59 | 6:15 | 5:40 | 5:30–6:30 |
        | Daily steps | 83 (Dec 1) | 4,701 | 10,573 | 15,093 | 12,400 | 8,000–12,000 |
        | Flux reading | 53 (Dec 1) | 47.8 | 47.4 | 49.5 | 48.1 | 45–50 |
        | Start spread (SD, min) | | 69 | 100 | 70 | 65 | under 60 |
        """
        let measures = """
        A page where every row is a different measure, so no column has one order.
        No header sorts here and no arrow is drawn:

        \(measureTable)
        """
        return if versions {
            """
            Five tools, by version, coverage, and owner:

            \(versionTable)

            The same run, by size, duration, and the day it started:

            \(toolTable)

            \(measures)
            """
        } else {
            """
            Five tools, and the values a table of tool output holds:

            \(toolTable)

            The same run, by version, coverage, and owner:

            \(versionTable)

            \(measures)
            """
        }
    }
}
#endif
