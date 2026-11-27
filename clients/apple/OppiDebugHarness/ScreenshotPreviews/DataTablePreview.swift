#if DEBUG
import UIKit

// MARK: - Data Table Preview

/// `SCREENSHOT_SCREEN=data-tables`: one assistant message whose chart shares a
/// column with a ` ```csv ` fence, which is what draws that fence as a linked
/// table, and one page per shape (`SCREENSHOT_TABLE_PAGE`). `narrow` (the
/// default) is a five-column table of short values, `wide` a twelve-column one
/// that must scroll sideways, and `linked` a three-column table with one
/// highlighted row. The card around a table hugs its columns, as a Markdown
/// table does, and fills the message only when they do not fit
/// (`NativeDataTableBlockView.cardWidth`); the `linked` page names its scroll
/// view `dataTable.highlighted` once the band is drawn, for
/// `OPPI_UI_VALIDATE_READY`.
final class DataTablePreviewController: PreviewRootController {
    init(root: AppRootEnvironment) {
        super.init(
            root: root,
            themeStore: root.themeStore,
            content: DataTablePreviewContent(page: ProcessInfo.processInfo.environment["SCREENSHOT_TABLE_PAGE"])
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

@MainActor
private final class DataTablePreviewContent: UIViewController {
    private let scrollView = UIScrollView()
    private let markdown = AssistantMarkdownContentView()
    private let message: String
    /// Draws the `linked` page's highlight band once its table is on screen.
    private let highlights: Bool
    /// Stands in for the chart a row tap shares from.
    private let highlightedBy = NSObject()
    private var appliedWidth: CGFloat = 0

    private static let margin: CGFloat = 16

    init(page: String?) {
        let (text, highlights) = Self.message(page: page)
        message = text
        self.highlights = highlights
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The page a chat's message is drawn on (`ThemePalette.ui.bg`), not the
        // table card's own `bgDark`: a card wider than its columns shows as one.
        view.backgroundColor = ThemeRuntimeState.currentPalette().ui.bg
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.accessibilityIdentifier = "dataTables.scroll"
        markdown.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        scrollView.addSubview(markdown)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            markdown.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 64),
            markdown.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            markdown.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: Self.margin),
            markdown.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -2 * Self.margin),
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width - 2 * Self.margin
        guard width > 0, abs(width - appliedWidth) > 0.5 else { return }
        appliedWidth = width
        markdown.hostLayoutWidth = width
        markdown.apply(configuration: .make(
            content: message,
            isStreaming: false,
            themeID: ThemeRuntimeState.currentThemeID()
        ))
        guard highlights else { return }
        // A tapped chart category, as the chart would share it: the table marks
        // the rows holding it, and neither changes size.
        view.layoutIfNeeded()
        markdown.vegaLiteSelections.toggleHighlight(["phase": .value(.string("Peak"))], from: highlightedBy)
        view.layoutIfNeeded()
        scrollView.accessibilityIdentifier = "dataTable.highlighted"
    }

    private static func message(page: String?) -> (text: String, highlights: Bool) {
        switch page {
        case "wide": return (wide, false)
        case "linked": return (linked, true)
        default: return (narrow, false)
        }
    }

    /// One day of the week the `narrow` and `wide` pages chart and show.
    private struct Day {
        let name: String
        let km: String
        let minutes: String
        let heartRate: String
        let cadence: String
        let phase: String
    }

    private static let week = [
        Day(name: "Mon", km: "8.0", minutes: "44", heartRate: "138", cadence: "172", phase: "Base"),
        Day(name: "Tue", km: "10.2", minutes: "55", heartRate: "141", cadence: "174", phase: "Base"),
        Day(name: "Wed", km: "6.0", minutes: "33", heartRate: "132", cadence: "170", phase: "Rest"),
        Day(name: "Thu", km: "12.4", minutes: "61", heartRate: "152", cadence: "176", phase: "Build"),
        Day(name: "Fri", km: "8.0", minutes: "43", heartRate: "139", cadence: "173", phase: "Base"),
        Day(name: "Sat", km: "21.1", minutes: "94", heartRate: "156", cadence: "178", phase: "Build"),
        Day(name: "Sun", km: "5.0", minutes: "31", heartRate: "128", cadence: "168", phase: "Rest"),
    ]

    /// Bars by day, coloured by phase: `day` is the column the table shares.
    private static var dailyVolumeChart: String {
        let values = week.map { #"{"day": "\#($0.name)", "km": \#($0.km), "phase": "\#($0.phase)"}"# }.joined(separator: ",")
        return """
        ```vega-lite
        {"title": "Daily volume", "height": 130, "data": {"values": [\(values)]},
         "mark": {"type": "bar", "cornerRadiusEnd": 3},
         "encoding": {"x": {"field": "day", "type": "ordinal", "title": null},
                      "y": {"field": "km", "type": "quantitative", "title": "km"},
                      "color": {"field": "phase", "type": "nominal"}}}
        ```
        """
    }

    /// Five short columns: the card hugs them on either device.
    private static var narrow: String {
        let rows = week.map { "\($0.name),\($0.km),\($0.minutes),\($0.heartRate),\($0.cadence)" }
        return """
        ## Last week

        ```csv
        day,km,min,hr,cad
        \(rows.joined(separator: "\n"))
        ```

        The same week as bars:

        \(dailyVolumeChart)
        """
    }

    /// One request line per day: twelve full columns, wider than any device.
    private static let endpoints = [
        "Mon,/v1/sessions,GET,us-west-2,41,96,180,128400,7,99.94,api-team,2026-11-24",
        "Tue,/v1/sessions/:id/messages,POST,us-west-2,58,142,310,96210,12,99.91,api-team,2026-11-25",
        "Wed,/v1/workspaces/:id/files,GET,eu-central-1,73,188,402,54880,3,99.97,files-team,2026-11-25",
        "Thu,/v1/git/status,GET,us-east-1,36,88,164,212050,9,99.92,git-team,2026-11-26",
        "Fri,/v1/terminals/:id,PATCH,ap-southeast-2,91,240,520,18340,1,99.99,rex-team,2026-11-26",
    ]

    private static var wide: String {
        let headers = "day,endpoint,method,region,p50_ms,p95_ms,p99_ms,requests,errors,budget,owner,deploy"
        return """
        ## Request budget, by endpoint

        ```csv
        \(headers)
        \(endpoints.joined(separator: "\n"))
        ```

        The same days as bars:

        \(dailyVolumeChart)
        """
    }

    /// One training block, with a week at peak: the highlight band is as wide as
    /// the card.
    private static let linked = """
    ## Training block

    ```csv
    week,km,phase
    1,42.5,Base
    2,48.1,Base
    3,55.0,Build
    4,61.2,Build
    5,38.4,Peak
    6,29.9,Taper
    ```

    ```vega-lite
    {"title": "Weekly volume", "height": 140, "data": {"values": [
       {"week": 1, "km": 42.5, "phase": "Base"}, {"week": 2, "km": 48.1, "phase": "Base"},
       {"week": 3, "km": 55.0, "phase": "Build"}, {"week": 4, "km": 61.2, "phase": "Build"},
       {"week": 5, "km": 38.4, "phase": "Peak"}, {"week": 6, "km": 29.9, "phase": "Taper"}]},
     "mark": {"type": "bar", "cornerRadiusEnd": 3},
     "encoding": {"x": {"field": "week", "type": "ordinal", "title": "Week"},
                  "y": {"field": "km", "type": "quantitative", "title": "km"},
                  "color": {"field": "phase", "type": "nominal"}}}
    ```
    """
}
#endif
