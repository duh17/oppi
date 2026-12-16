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
        let page = ProcessInfo.processInfo.environment["SCREENSHOT_TABLE_PAGE"]
        let content: UIViewController = if page == "large" {
            LargeTablePreviewContent(
                filter: ProcessInfo.processInfo.environment["SCREENSHOT_TABLE_FILTER"],
                scrollX: ProcessInfo.processInfo.environment["SCREENSHOT_TABLE_SCROLL_X"].flatMap(Double.init)
            )
        } else {
            DataTablePreviewContent(page: page)
        }
        super.init(
            root: root,
            themeStore: root.themeStore,
            content: content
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
    /// A category already shared when the page opens, as a scrubbed chart would:
    /// draws the highlight band once its table is on screen.
    private let highlight: VegaLiteLinkFields?
    /// Stands in for the chart a row tap shares from.
    private let highlightedBy = NSObject()
    private var appliedWidth: CGFloat = 0

    private static let margin: CGFloat = 16

    init(page: String?) {
        let (text, highlight) = Self.message(page: page)
        message = text
        self.highlight = highlight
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
        guard let highlight else { return }
        // A tapped chart category, as the chart would share it: the table marks
        // the rows holding it, and neither changes size.
        view.layoutIfNeeded()
        markdown.vegaLiteSelections.toggleHighlight(highlight, from: highlightedBy)
        view.layoutIfNeeded()
        scrollView.accessibilityIdentifier = "dataTable.highlighted"
    }

    private static func message(page: String?) -> (text: String, highlight: VegaLiteLinkFields?) {
        switch page {
        case "wide": return (wide, nil)
        case "linked": return (linked, ["phase": .value(.string("Peak"))])
        case "tools": return (tools, ["tool": .value(.string("web_fetch"))])
        default: return (narrow, nil)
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

    /// The tool report a health dashboard draws (`routing-tools.csv`): a linked
    /// ` ```csv ` table with a chart over its tool column, and a Markdown table of
    /// the same numbers below it. `web_fetch` starts highlighted, so sorting moves
    /// a marked row.
    private struct ToolRow {
        let tool: String
        let calls: Int
        let errors: Int
        let errPct: String
        let duration: Int
    }

    private static let toolRows = [
        ToolRow(tool: "bash", calls: 53936, errors: 1370, errPct: "2.5", duration: 682),
        ToolRow(tool: "read", calls: 8216, errors: 196, errPct: "2.4", duration: 54),
        ToolRow(tool: "edit", calls: 6013, errors: 86, errPct: "1.4", duration: 13),
        ToolRow(tool: "background_job", calls: 2583, errors: 50, errPct: "1.9", duration: 9),
        ToolRow(tool: "codemode", calls: 1195, errors: 26, errPct: "2.2", duration: 1262),
        ToolRow(tool: "web_fetch", calls: 350, errors: 20, errPct: "5.7", duration: 3553),
        ToolRow(tool: "notebook_todo", calls: 138, errors: 15, errPct: "10.9", duration: 216),
    ]

    private static var tools: String {
        let rows = toolRows.map { "\($0.tool),\($0.calls),\($0.errors),\($0.errPct),\($0.duration)" }
        let chartRows = toolRows.map {
            #"{"tool": "\#($0.tool)", "calls": \#($0.calls), "err_pct": \#($0.errPct)}"#
        }.joined(separator: ",")
        let markdownRows = toolRows.prefix(4).map { "| \($0.tool) | \($0.calls) | \($0.errPct) |" }
        return """
        ## Tool health

        ```csv
        tool,calls,errors,err_pct,duration_avg_ms
        \(rows.joined(separator: "\n"))
        ```

        ```vega-lite
        {"title": "Calls by tool", "height": 100, "data": {"values": [\(chartRows)]},
         "mark": {"type": "bar", "cornerRadiusEnd": 3},
         "encoding": {"x": {"field": "tool", "type": "nominal", "title": null},
                      "y": {"field": "calls", "type": "quantitative", "title": "calls"}}}
        ```

        The same numbers as a table:

        | tool | calls | err_pct |
        | --- | :---: | ---: |
        \(markdownRows.joined(separator: "\n"))
        """
    }
}

/// `SCREENSHOT_SCREEN=data-tables` with `SCREENSHOT_TABLE_PAGE=large`:
/// opens a synthetic 20,000-row × 20-column CSV in the real full-screen viewer.
/// Supports `SCREENSHOT_TABLE_FILTER` and `SCREENSHOT_TABLE_SCROLL_X`, then
/// publishes `dataTable.largeReady` once async parsing, filtering, and horizontal
/// scroll have settled.
@MainActor
private final class LargeTablePreviewContent: UIViewController {
    private let initialFilter: String?
    private let initialScrollX: Double?
    private var reader: FullScreenCodeViewController?
    private var setupTask: Task<Void, Never>?
    private var didPrepare = false

    init(filter: String?, scrollX: Double?) {
        self.initialFilter = filter
        self.initialScrollX = scrollX
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        setupTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = ThemeRuntimeState.currentPalette().ui.bgDark
        let csv = Self.makeSyntheticCSV(rowCount: 20_000)
        let controller = FullScreenCodeViewController(
            content: .fromText(csv, filePath: "telemetry-20k.csv"),
            presentationMode: .pane(title: "telemetry-20k.csv", onDismiss: {})
        )
        reader = controller
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        controller.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didPrepare else { return }
        didPrepare = true
        setupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.view.layoutIfNeeded()
            guard let tableView = Self.find(DelimitedTableRenderView.self, in: self.view) else { return }
            await tableView.waitForPendingWorkForTesting()
            if let filter = self.initialFilter, !filter.isEmpty {
                tableView.setFilterQuery(filter, immediate: true)
                await tableView.waitForPendingWorkForTesting()
            }
            self.view.layoutIfNeeded()
            if let scrollX = self.initialScrollX,
               let grid = Self.find(UICollectionView.self, in: tableView) {
                grid.layoutIfNeeded()
                let maxX = max(0, grid.contentSize.width - grid.bounds.width)
                grid.setContentOffset(CGPoint(x: min(CGFloat(scrollX), maxX), y: grid.contentOffset.y), animated: false)
                grid.layoutIfNeeded()
            }
            let marker = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
            marker.alpha = 0.02
            marker.isUserInteractionEnabled = false
            marker.isAccessibilityElement = true
            marker.accessibilityIdentifier = "dataTable.largeReady"
            marker.accessibilityLabel = "ready"
            self.view.addSubview(marker)
        }
    }

    private static func find<T: UIView>(_ type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = find(type, in: subview) { return match }
        }
        return nil
    }

    private static func makeSyntheticCSV(rowCount: Int) -> String {
        let services = ["gateway", "ledger", "indexer", "worker", "billing", "search", "notify", "cache"]
        let regions = ["us-west-2", "us-east-1", "eu-west-1", "eu-central-1", "ap-northeast-1"]
        let envs = ["prod", "stage", "canary"]
        let methods = ["GET", "POST", "PUT", "PATCH", "DELETE"]
        let owners = ["platform", "data-eng", "payments", "core-api", "infra"]
        let notes = [
            "steady state",
            "\"burst, autoscaled\"",
            "warm cache hit",
            "\"retry, recovered\"",
            "canary check",
        ]

        var lines: [String] = []
        lines.reserveCapacity(rowCount + 1)
        lines.append("id,service,region,env,method,status,p50_ms,p95_ms,p99_ms,rps,errors,err_pct,cpu_pct,mem_mb,disk_gb,net_mbps,pod,version,owner,note")
        for i in 1 ... rowCount {
            let service = services[i % services.count]
            let region = regions[(i / 3) % regions.count]
            let env = envs[(i / 7) % envs.count]
            let method = methods[i % methods.count]
            let status = (i % 29 == 0) ? 503 : ((i % 13 == 0) ? 429 : 200)
            let p50 = 12 + (i * 7) % 85
            let p95 = p50 + 25 + (i * 11) % 140
            let p99 = p95 + 40 + (i * 13) % 210
            let rps = 120 + (i * 19) % 4_800
            let errors = status == 200 ? (i % 4) : (12 + i % 45)
            let errPct = String(format: "%.2f", Double(errors) / Double(max(rps, 1)) * 100.0)
            let cpu = 18 + (i * 5) % 74
            let mem = 256 + (i * 17) % 3_584
            let disk = 10 + (i * 3) % 240
            let net = 45 + (i * 23) % 920
            let pod = "\(service)-\(i % 24)"
            let version = "v2.\((i / 500) % 9).\(i % 12)"
            let owner = owners[(i / 5) % owners.count]
            let note = notes[i % notes.count]
            lines.append("EVT-\(String(format: "%05d", i)),\(service),\(region),\(env),\(method),\(status),\(p50),\(p95),\(p99),\(rps),\(errors),\(errPct),\(cpu),\(mem),\(disk),\(net),\(pod),\(version),\(owner),\(note)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
#endif
