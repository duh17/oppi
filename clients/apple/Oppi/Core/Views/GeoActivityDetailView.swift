import CoreLocation
import UIKit

/// A recorded activity opened full screen: the map of its track on top (when
/// it has positions), then an opaque scrolling page with the headline stats,
/// one native chart per metric the file has (pace, heart rate, elevation,
/// cadence, power), the device laps and the splits.
///
/// The charts, tables and map link through one `VegaLiteSelectionStore` by
/// column name (`GeoActivity.linkColumns`): scrubbing a chart moves a dot
/// along the track and every other chart's cursor; tapping a lap or split
/// row highlights its stretch of track and dims the rest of each chart.
/// Sections the file has nothing for are left out. Units follow the locale
/// as `GeoActivity` picks them.
@MainActor
final class GeoActivityDetailView: UIView, ReaderBody, VegaLiteSelectionScope, VegaLiteSelectionObserver {
    let vegaLiteSelections = VegaLiteSelectionStore()

    private let activity: GeoActivity
    private let locale: Locale
    private let palette: ThemePalette
    private let mapView: GeoJSONMapView?
    /// The map's vertices with the charts' link columns.
    private let mapFeatures: GeoJSONLinkedFeatures?
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let metricsGrid = UIStackView()
    private var metricTiles: [UIView] = []
    private var metricColumns = 0
    private var tableRows: [ActivityTableRow] = []
    private var stackedConstraints: [NSLayoutConstraint] = []
    private var sideBySideConstraints: [NSLayoutConstraint] = []
    private var isSideBySide: Bool?
    private var bottomInset: CGFloat = 0

    /// The share of the height the map takes above the page.
    private static let mapHeightFraction: CGFloat = 0.36
    private static let contentInset: CGFloat = 16

    init(plan: GeoJSONViewerPlan, activity: GeoActivity, palette: ThemePalette = ThemeRuntimeState.currentPalette(), locale: Locale = .current) {
        self.activity = activity
        self.locale = locale
        self.palette = palette
        if activity.hasPositions {
            mapView = GeoJSONMapView(plan: plan, allowsInteraction: true, showsActivitySummary: false)
            mapFeatures = Self.linkedFeatures(of: activity, locale: locale)
        } else {
            mapView = nil
            mapFeatures = nil
        }
        super.init(frame: .zero)
        vegaLiteSelections.addObserver(self)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: ReaderBody

    func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        _ = preferences
    }

    func setBottomContentInset(_ inset: CGFloat) {
        bottomInset = inset
        scrollView.contentInset.bottom = inset
        scrollView.verticalScrollIndicatorInsets.bottom = inset
    }

    // MARK: Links

    func linkChanged(_ change: VegaLiteSelectionStore.Change) {
        let summary = mapView?.follow(vegaLiteSelections, in: mapFeatures)
        mapView?.accessibilityValue = summary
        guard change == .highlight else { return }
        let fields = vegaLiteSelections.highlight?.fields
        for row in tableRows {
            row.isSelected = fields == [row.column: .value(.number(Double(row.number)))]
        }
    }

    /// The map's vertices with each sample's link columns: the samples with a
    /// position, one line per segment.
    private static func linkedFeatures(of activity: GeoActivity, locale: Locale) -> GeoJSONLinkedFeatures {
        let columns = activity.linkColumns(locale: locale)
        var coordinates: [CLLocationCoordinate2D] = []
        var lines: [Int?] = []
        var values: [String: [VegaLiteValue]] = columns.mapValues { _ in [] }
        var index = 0
        for (line, segment) in activity.segments.enumerated() {
            for sample in segment {
                defer { index += 1 }
                guard let latitude = sample.latitude, let longitude = sample.longitude else { continue }
                coordinates.append(CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
                lines.append(line)
                for (field, column) in columns {
                    let value = index < column.count ? column[index] : nil
                    values[field]?.append(value.map { .number($0) } ?? .null)
                }
            }
        }
        return GeoJSONLinkedFeatures(
            coordinates: coordinates,
            lines: lines,
            rows: VegaLiteLinkedRows(count: coordinates.count, columns: values)
        )
    }

    // MARK: Layout

    override func layoutSubviews() {
        let sideBySide = mapView != nil && bounds.width > bounds.height && bounds.width >= 600
        if sideBySide != isSideBySide {
            isSideBySide = sideBySide
            NSLayoutConstraint.deactivate(sideBySide ? stackedConstraints : sideBySideConstraints)
            NSLayoutConstraint.activate(sideBySide ? sideBySideConstraints : stackedConstraints)
        }
        super.layoutSubviews()
        let width = scrollView.bounds.width - 2 * Self.contentInset
        let columns = width >= 560 ? 4 : (traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 1 : 2)
        if columns != metricColumns, width > 0 {
            arrangeMetrics(columns: columns)
        }
    }

    private func setupViews() {
        let ui = palette.ui
        backgroundColor = ui.bg

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.backgroundColor = ui.bg
        scrollView.alwaysBounceVertical = true
        scrollView.accessibilityIdentifier = "activity.scroll"
        addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.spacing = 20
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: Self.contentInset),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -Self.contentInset),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: Self.contentInset),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -Self.contentInset),
        ])

        if let mapView {
            mapView.translatesAutoresizingMaskIntoConstraints = false
            mapView.accessibilityIdentifier = "activity.map"
            addSubview(mapView)
            stackedConstraints = [
                mapView.topAnchor.constraint(equalTo: topAnchor),
                mapView.leadingAnchor.constraint(equalTo: leadingAnchor),
                mapView.trailingAnchor.constraint(equalTo: trailingAnchor),
                mapView.heightAnchor.constraint(equalTo: heightAnchor, multiplier: Self.mapHeightFraction),
                scrollView.topAnchor.constraint(equalTo: mapView.bottomAnchor),
                scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
                scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
            sideBySideConstraints = [
                mapView.topAnchor.constraint(equalTo: topAnchor),
                mapView.leadingAnchor.constraint(equalTo: leadingAnchor),
                mapView.bottomAnchor.constraint(equalTo: bottomAnchor),
                mapView.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.45),
                scrollView.topAnchor.constraint(equalTo: topAnchor),
                scrollView.leadingAnchor.constraint(equalTo: mapView.trailingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
                scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
        } else {
            stackedConstraints = [
                scrollView.topAnchor.constraint(equalTo: topAnchor),
                scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
                scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
            sideBySideConstraints = stackedConstraints
        }

        if let heading = activity.heading(locale: locale) {
            let label = makeLabel(heading, style: .subheadline, weight: .semibold, color: ui.fgDim)
            label.numberOfLines = 0
            label.accessibilityIdentifier = "activity.heading"
            label.accessibilityTraits = .header
            contentStack.addArrangedSubview(label)
            contentStack.setCustomSpacing(10, after: label)
        }

        metricTiles = activity.metrics(locale: locale).map { makeMetricTile($0) }
        metricsGrid.axis = .vertical
        metricsGrid.spacing = 10
        if !metricTiles.isEmpty {
            contentStack.addArrangedSubview(metricsGrid)
            arrangeMetrics(columns: 2)
        }

        let colors: [GeoActivity.ChartMetric: String] = [
            .pace: Self.css(ui.blue),
            .heartRate: Self.css(ui.red),
            .elevation: Self.css(ui.green),
            .cadence: Self.css(ui.purple),
            .power: Self.css(ui.orange),
        ]
        let source = VegaLiteChartLoader.Source(resourceAccess: .empty, sourceDirectory: nil)
        for chart in activity.charts(locale: locale, colors: colors) {
            let block = NativeVegaLiteBlockView()
            // Named by its spec: `vegaLite.chart.open.activityPace`.
            block.applyAsChart(code: chart.spec, source: source, palette: palette)
            contentStack.addArrangedSubview(block)
        }

        for table in [activity.lapsTable(locale: locale), activity.splitsTable(locale: locale)].compactMap({ $0 }) {
            contentStack.addArrangedSubview(makeTable(table))
        }
    }

    /// Lays the metric tiles out `columns` to a row, padding the last row so
    /// tiles line up.
    private func arrangeMetrics(columns: Int) {
        metricColumns = columns
        for row in metricsGrid.arrangedSubviews {
            row.removeFromSuperview()
        }
        for start in stride(from: 0, to: metricTiles.count, by: columns) {
            let row = UIStackView()
            row.axis = .horizontal
            row.distribution = .fillEqually
            row.alignment = .fill
            row.spacing = 10
            let tiles = metricTiles[start ..< min(start + columns, metricTiles.count)]
            tiles.forEach(row.addArrangedSubview)
            for _ in tiles.count ..< columns {
                row.addArrangedSubview(UIView())
            }
            metricsGrid.addArrangedSubview(row)
        }
    }

    private func makeMetricTile(_ metric: GeoActivity.Metric) -> UIView {
        let ui = palette.ui
        let tile = UIView()
        tile.backgroundColor = ui.bgHighlight
        tile.layer.cornerRadius = 12
        tile.layer.cornerCurve = .continuous
        tile.isAccessibilityElement = true
        tile.accessibilityIdentifier = "activity.metric.\(metric.id)"
        tile.accessibilityLabel = "\(metric.title): \(metric.spoken)"

        let title = makeLabel(metric.title, style: .footnote, weight: .medium, color: ui.fgDim)
        let value = makeLabel(metric.value, style: .title2, weight: .semibold, color: ui.fg, monospacedDigits: true)
        value.adjustsFontSizeToFitWidth = true
        value.minimumScaleFactor = 0.6
        let stack = UIStackView(arrangedSubviews: [title, value])
        stack.axis = .vertical
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: tile.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -12),
        ])
        return tile
    }

    private func makeTable(_ table: GeoActivity.Table) -> UIView {
        let ui = palette.ui
        let section = UIStackView()
        section.axis = .vertical
        section.spacing = 0
        section.accessibilityIdentifier = "activity.\(table.column).table"

        let title = makeLabel(table.title, style: .headline, weight: .semibold, color: ui.fg)
        title.accessibilityTraits = .header
        section.addArrangedSubview(title)
        section.setCustomSpacing(8, after: title)

        let header = ActivityTableRow(cells: table.headers, isHeader: true, palette: ui)
        header.isAccessibilityElement = false
        header.accessibilityElementsHidden = true
        section.addArrangedSubview(header)

        for row in table.rows {
            let view = ActivityTableRow(cells: row.cells, isHeader: false, palette: ui)
            view.column = table.column
            view.number = row.number
            view.accessibilityIdentifier = "activity.\(table.column).\(row.number)"
            view.accessibilityLabel = row.spoken
            view.accessibilityHint = String(localized: "Highlights it on the map and charts")
            view.addTarget(self, action: #selector(handleRowTap(_:)), for: .touchUpInside)
            tableRows.append(view)
            section.addArrangedSubview(view)
        }
        return section
    }

    @objc private func handleRowTap(_ row: ActivityTableRow) {
        AppHaptics.selectionChanged()
        vegaLiteSelections.toggleHighlight([row.column: .value(.number(Double(row.number)))], from: row)
    }

    private func makeLabel(
        _ text: String,
        style: UIFont.TextStyle,
        weight: UIFont.Weight,
        color: UIColor,
        monospacedDigits: Bool = false
    ) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .scaled(style, weight, monospacedDigits: monospacedDigits)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = color
        return label
    }

    /// `#rrggbb` of `color` in this view's appearance, for a chart's mark.
    private static func css(_ color: UIColor) -> String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func byte(_ value: CGFloat) -> Int { Int((max(0, min(1, value)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(red), byte(green), byte(blue))
    }
}

/// One row of an activity's laps or splits table: the first column narrow,
/// the rest sharing the width, digits aligned. A tap highlights the row's lap
/// or split; the selected row is tinted.
@MainActor
final class ActivityTableRow: UIControl {
    var column = ""
    var number = 0
    private let palette: ThemeUIKitPalette
    private let isHeader: Bool

    override var isSelected: Bool {
        didSet { updateBackground() }
    }

    override var isHighlighted: Bool {
        didSet { updateBackground() }
    }

    init(cells: [String], isHeader: Bool, palette: ThemeUIKitPalette) {
        self.palette = palette
        self.isHeader = isHeader
        super.init(frame: .zero)
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        isAccessibilityElement = !isHeader
        accessibilityTraits = .button

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 8
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        var labels: [UILabel] = []
        for (index, text) in cells.enumerated() {
            let label = UILabel()
            label.text = text
            label.font = isHeader ? .scaled(.footnote, .medium) : .scaled(.subheadline, index == 0 ? .semibold : .regular, monospacedDigits: true)
            label.adjustsFontForContentSizeCategory = true
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.7
            label.textColor = isHeader || index == 0 ? palette.fgDim : palette.fg
            label.textAlignment = index == 0 ? .natural : .right
            labels.append(label)
            stack.addArrangedSubview(label)
        }
        var constraints = [
            stack.topAnchor.constraint(equalTo: topAnchor, constant: isHeader ? 4 : 9),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: isHeader ? -4 : -9),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ]
        if let first = labels.first, labels.count > 1 {
            constraints.append(first.widthAnchor.constraint(equalTo: stack.widthAnchor, multiplier: 0.18))
            for label in labels.dropFirst(2) {
                constraints.append(label.widthAnchor.constraint(equalTo: labels[1].widthAnchor))
            }
        }
        NSLayoutConstraint.activate(constraints)
        if !isHeader {
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func updateBackground() {
        guard !isHeader else { return }
        backgroundColor = if isSelected {
            palette.yellow.withAlphaComponent(0.28)
        } else if isHighlighted {
            palette.bgHighlight
        } else {
            .clear
        }
        accessibilityTraits = isSelected ? [.button, .selected] : .button
    }
}
