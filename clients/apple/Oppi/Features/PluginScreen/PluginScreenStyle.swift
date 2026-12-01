import UIKit

/// How every plugin page draws its rows: a dense table in the theme's code colours, the same for
/// every page and every plugin. It reads only a row's kind and fields and the theme palette.
///
/// - Each section is one flat sheet of the code-block surface (`bgDark`, edged in
///   `mdCodeBlockBorder`, `cornerRadius`) that holds its header, rows and footer
///   (`PluginScreenSheetView`). Sections of only notes, tiles and documents stand on the page.
/// - Hairlines run the sheet's full width between items; an item's open detail keeps its lines at
///   the item's title, so the detail reads as the item's.
/// - Metadata is monospaced: headers, the status line, counts and percentages, in the syntax
///   colours. Titles and descriptions keep the proportional face, so long text stays readable.
/// - An item: its title with its count right-aligned on the same line, its subtitle under it, then
///   one line of status, bar and percentage, the percentage under the count.
/// - Flat: fills and strokes only, no gradient or material. Nothing animates: only the chat
///   timeline does.
@MainActor
enum PluginScreenStyle {
    /// The sheet's corners, and the action button's.
    static let cornerRadius: CGFloat = 3

    /// An item's symbol column and the space after it: where its title starts.
    static let symbolWidth: CGFloat = 20
    static let symbolGap: CGFloat = 12

    /// An item row's content insets; with the 44 pt floor, a title alone is still a full row.
    static let itemInsets = NSDirectionalEdgeInsets(top: 11, leading: 0, bottom: 11, trailing: 0)

    /// The space between an item's lines.
    static let lineSpacing: CGFloat = 5

    /// The trailing columns every item lines up on: its count, one width whatever the time it
    /// says; its action's button, one width whatever its title, on its title's line; then one slot
    /// for its chevron or disclosure. In a section where any item has an action, every item keeps
    /// the button's and the chevron's, empty where it has no button or chevron, so the numbers,
    /// the buttons and the chevrons each stand in one column down the sheet, a detail row's too.
    static let actionWidth: CGFloat = 64
    static let chevronWidth: CGFloat = 22

    /// The count's column: as wide as the widest time it says under 100 hours (`10:03:22`) in its
    /// monospaced face, so a tick from `0:59` to `1:00`, `59:59` to `1:00:00` or `9:59:59` to
    /// `10:00:00` moves nothing on the row. A count past that widens its own column rather than cut.
    static func countWidth(_ font: UIFont) -> CGFloat {
        ceil(("00:00:00" as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The status's column on an item's metadata line when a bar follows it, so the bars of
    /// consecutive items start at one edge: at least this wide at the default text size, scaled
    /// with the status's text style. A longer status widens it and pushes its bar along.
    static var statusColumn: CGFloat { UIFontMetrics(forTextStyle: .caption1).scaledValue(for: 80) }

    /// The gutter between an item's numbers (its count and percentage, right-aligned) and its own
    /// action's button, so the button reads as a control, not as another column of the figures.
    static let actionGutter: CGFloat = 12

    /// How far a sheet stands in from the list's edges, by the width the list has: a narrow
    /// container (a phone, a drawer, a side pane) gets the phone's inset whatever the device.
    static func sheetInset(containerWidth: CGFloat) -> CGFloat {
        containerWidth >= 600 ? 20 : 16
    }

    /// The space between one section and the next, the layout's inter-section spacing: outside
    /// every sheet, so a sheet ends where its section's last row or footer does.
    static let sheetGap: CGFloat = 22

    /// The space inside a sheet under its last row or footer.
    static let sheetBottomPadding: CGFloat = 6

    /// Readies a layout that lays out these sections (`tableSection`): its sheets' decoration, and
    /// the gap between sections. Whatever builds such a layout calls this on it.
    static func prepare(_ layout: UICollectionViewLayout) {
        layout.register(PluginScreenSheetView.self, forDecorationViewOfKind: PluginScreenSheetView.kind)
        guard let layout = layout as? UICollectionViewCompositionalLayout else { return }
        let configuration = layout.configuration
        configuration.interSectionSpacing = sheetGap
        layout.configuration = configuration
    }

    /// The hairlines between rows, and the sheet's edge.
    static func rule(_ palette: ThemePalette) -> UIColor { palette.ui.mdCodeBlockBorder }

    /// Monospaced metadata in `style`.
    static func mono(_ style: UIFont.TextStyle, _ weight: UIFont.Weight = .regular) -> UIFont {
        .scaledMonospaced(style, weight)
    }

    // MARK: - Headers and rows

    /// A section's header: its words in the monospaced face, upper-cased, in the comment colour.
    static func decorate(header content: inout UIListContentConfiguration, palette: ThemePalette) {
        content.textProperties.font = mono(.caption1, .semibold)
        content.textProperties.color = palette.ui.syntaxComment
        content.textProperties.transform = .uppercase
        content.directionalLayoutMargins.top = 12
        content.directionalLayoutMargins.bottom = 9
    }

    /// A section's footer: prose, so proportional, quiet.
    static func decorate(footer content: inout UIListContentConfiguration, palette: ThemePalette) {
        content.textProperties.font = .scaled(.caption1)
        content.textProperties.color = palette.ui.comment
        content.directionalLayoutMargins.top = 6
        content.directionalLayoutMargins.bottom = 10
    }

    /// A row on its sheet: clear, so the sheet shows through; dimmed while its button is pressed.
    static func paintRow(_ cell: UICollectionViewListCell, palette: ThemePalette) {
        cell.configurationUpdateHandler = { cell, state in
            var background = UIBackgroundConfiguration.clear()
            let pressed = (cell as? SidebarListCell).map { !$0.element.isHidden && $0.element.isHighlighted } ?? state.isHighlighted
            if pressed { background.backgroundColor = palette.ui.fg.withAlphaComponent(0.08) }
            cell.backgroundConfiguration = background
        }
        cell.setNeedsUpdateConfiguration()
    }

    // MARK: - Item

    /// An item: its symbol, title, count and action's button on one line; its subtitle; its status,
    /// bar and percentage. `count` is the page clock's label for `since`, which the caller makes;
    /// `action` the row's own button, and `reservesAction` keeps its column where the row has none.
    /// `icon` is the row's chosen icon (`IconChoiceUIView`, `symbolWidth` square), which leads the
    /// row in the symbol's column instead of its symbol.
    static func item(
        _ row: PluginScreenRow, palette: ThemePalette, tone: UIColor?, count: PluginScreenElapsedLabel?,
        action: UIButton? = nil, reservesAction: Bool = false, chevron: UIButton? = nil, icon: UIView? = nil
    ) -> UIView {
        let title = ControlRowViews.label(row.title, style: .subheadline, weight: .semibold, color: palette.ui.fg, lines: 2)
        var first: [UIView] = [title, ControlRowViews.spacer()]
        if let count {
            let font = mono(.subheadline)
            count.font = font
            count.textColor = palette.ui.syntaxNumber
            count.textAlignment = .right
            count.widthAnchor.constraint(greaterThanOrEqualToConstant: countWidth(font)).isActive = true
            count.setContentCompressionResistancePriority(.required, for: .horizontal)
            first.append(count)
        }
        // The button on the title's line, at its baseline: an item's action and a detail row's
        // stand at one height on their rows, whatever the lines under them.
        let actionSlotWidth = max(actionWidth, action?.intrinsicContentSize.width ?? 0)
        let column = slot(action, width: actionSlotWidth, reserves: reservesAction)
        // The detail's chevron beside it, in its own column; kept empty where the section keeps the
        // button's and this row has no detail.
        let chevronColumn = slot(chevron, width: chevronWidth, reserves: reservesAction)
        let columns = [column, chevronColumn].compactMap { $0 }
        first += columns
        let spacing: CGFloat = 8
        let firstLine = ControlRowViews.stack(first, axis: .horizontal, spacing: spacing, alignment: .firstBaseline)
        // The gutter between the figures and the control, so the button reads as a control.
        let gutter = column == nil ? spacing : actionGutter
        if let count { firstLine.setCustomSpacing(gutter, after: count) }
        // What the columns after the count take of the line: the percentage stands clear of them.
        let columnsWidth = (column == nil ? 0 : actionSlotWidth) + (chevronColumn == nil ? 0 : chevronWidth)
            + spacing * CGFloat(max(columns.count - 1, 0)) + (columns.isEmpty ? 0 : gutter)
        var lines: [UIView] = [firstLine]
        if let subtitle = row.subtitle {
            lines.append(ControlRowViews.label(subtitle, style: .footnote, color: palette.ui.comment))
        }
        if let facts = facts(row, palette: palette, tone: tone) {
            // The percentage stands under the count, clear of the button's and chevron's columns.
            if columnsWidth > 0, row.progress != nil {
                let room = UIView()
                room.widthAnchor.constraint(equalToConstant: columnsWidth).isActive = true
                lines.append(ControlRowViews.stack([facts, room], axis: .horizontal, spacing: 0, alignment: .center))
            } else {
                lines.append(facts)
            }
        }
        let text = ControlRowViews.stack(lines, spacing: lineSpacing)
        if let icon {
            // Centred on the title's line, in the symbol's column.
            let lead = UIView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            lead.addSubview(icon)
            NSLayoutConstraint.activate([
                lead.widthAnchor.constraint(equalToConstant: symbolWidth),
                lead.heightAnchor.constraint(equalToConstant: UIFont.scaled(.subheadline).lineHeight + 2),
                icon.centerXAnchor.constraint(equalTo: lead.centerXAnchor),
                icon.centerYAnchor.constraint(equalTo: lead.centerYAnchor),
            ])
            return ControlRowViews.stack([lead, text], axis: .horizontal, spacing: symbolGap, alignment: .top)
        }
        guard let symbol = row.symbol else { return text }
        let image = UIImageView(image: UIImage(systemName: symbol))
        image.tintColor = palette.ui.comment
        image.contentMode = .center
        image.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: .scaled(.subheadline, .medium))
        image.setContentHuggingPriority(.required, for: .horizontal)
        image.widthAnchor.constraint(equalToConstant: symbolWidth).isActive = true
        // On the title's line, not centred on the whole row.
        image.heightAnchor.constraint(equalToConstant: UIFont.scaled(.subheadline).lineHeight + 2).isActive = true
        return ControlRowViews.stack([image, text], axis: .horizontal, spacing: symbolGap, alignment: .top)
    }

    /// A trailing column on an item's first line, `width` wide: its control, or the column kept
    /// empty; nil where the section keeps none. An action's column is the button's own width when
    /// its title needs more: a title never wraps.
    private static func slot(_ control: UIButton?, width: CGFloat, reserves: Bool) -> UIView? {
        guard let control else {
            guard reserves else { return nil }
            let empty = UIView()
            empty.isAccessibilityElement = false
            empty.widthAnchor.constraint(equalToConstant: width).isActive = true
            empty.heightAnchor.constraint(equalToConstant: 1).isActive = true
            return empty
        }
        control.widthAnchor.constraint(equalToConstant: width).isActive = true
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        return control
    }

    /// The item's metadata line: its status as a dot of its tone and its words, then its bar and
    /// percentage; nil when it has neither.
    private static func facts(_ row: PluginScreenRow, palette: ThemePalette, tone: UIColor?) -> UIView? {
        var facts: [UIView] = []
        if let status = row.status {
            let color = tone ?? palette.ui.syntaxComment
            let text = NSMutableAttributedString(string: "● ", attributes: [.font: mono(.caption1, .bold), .foregroundColor: color])
            text.append(NSAttributedString(string: status.text, attributes: [.font: mono(.caption1, .medium), .foregroundColor: color]))
            let label = UILabel()
            label.attributedText = text
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.setContentHuggingPriority(.required, for: .horizontal)
            if row.progress != nil {
                // One column, so the bars after it start at one edge down the sheet; one line,
                // so a longer status pushes its bar along instead of wrapping.
                label.numberOfLines = 1
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
                label.widthAnchor.constraint(greaterThanOrEqualToConstant: statusColumn).isActive = true
            }
            facts.append(label)
        }
        if let progress = row.progress {
            if row.status == nil {
                // The status's column, empty, so the bar starts where its neighbours' do.
                let column = UIView()
                column.widthAnchor.constraint(equalToConstant: statusColumn).isActive = true
                column.heightAnchor.constraint(equalToConstant: 0).isActive = true
                facts.append(column)
            }
            let value = min(max(progress, 0), 1)
            facts.append(PluginScreenProgressBar(progress: value, fill: tone ?? palette.ui.syntaxFunction, track: rule(palette)))
            let percent = ControlRowViews.label(
                value.formatted(.percent.precision(.fractionLength(0))), style: .caption1, color: palette.ui.syntaxNumber, lines: 1
            )
            percent.font = mono(.caption1)
            percent.textAlignment = .right
            percent.setContentHuggingPriority(.required, for: .horizontal)
            percent.setContentCompressionResistancePriority(.required, for: .horizontal)
            percent.widthAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
            facts.append(percent)
        } else if !facts.isEmpty {
            facts.append(ControlRowViews.spacer())
        }
        guard !facts.isEmpty else { return nil }
        return ControlRowViews.stack(facts, axis: .horizontal, spacing: 10, alignment: .center)
    }

    // MARK: - Controls and fields

    /// An item's own action: a squared, outlined button in its tint, its title monospaced.
    static func actionConfiguration(title: String, tint: UIColor) -> UIButton.Configuration {
        var configuration = UIButton.Configuration.bordered()
        configuration.buttonSize = .mini
        configuration.title = title
        configuration.titleLineBreakMode = .byClipping
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = mono(.footnote, .semibold)
            return attributes
        }
        configuration.cornerStyle = .fixed
        configuration.background.cornerRadius = cornerRadius
        configuration.background.strokeColor = tint.withAlphaComponent(0.6)
        configuration.background.strokeWidth = 1
        configuration.baseForegroundColor = tint
        configuration.baseBackgroundColor = tint.withAlphaComponent(0.1)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 6, bottom: 5, trailing: 6)
        return configuration
    }

    /// A `value` row: its label and its value trailing; a `mono` one is a key and its value, both
    /// monospaced, the key in the comment colour.
    static func valueRow(_ row: PluginScreenRow, palette: ThemePalette) -> UIView {
        let mono = row.mono == true
        let key = ControlRowViews.label(row.label, style: .subheadline, color: mono ? palette.ui.syntaxComment : palette.ui.fg, lines: 1)
        let value = ControlRowViews.label(row.stringValue, style: .subheadline, color: mono ? palette.ui.fg : palette.ui.comment)
        if mono {
            key.font = Self.mono(.subheadline)
            value.font = Self.mono(.subheadline)
        } else {
            value.font = .scaled(.subheadline, monospacedDigits: true)
        }
        value.textAlignment = .right
        key.setContentHuggingPriority(.required, for: .horizontal)
        key.setContentCompressionResistancePriority(.required, for: .horizontal)
        return ControlRowViews.stack([key, value], axis: .horizontal, spacing: 12, alignment: .firstBaseline)
    }
}

/// The flat sheet behind one section: a section background decoration, painted from the theme when
/// it is made and again when the theme changes.
final class PluginScreenSheetView: UICollectionReusableView {
    static let kind = "pluginScreen.sheet"

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerRadius = PluginScreenStyle.cornerRadius
        layer.cornerCurve = .continuous
        NotificationCenter.default.addObserver(self, selector: #selector(paint), name: .oppiThemeDidChange, object: nil)
        paint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func layoutSubviews() {
        super.layoutSubviews()
        // One pixel, which needs the screen this sheet is on.
        layer.borderWidth = 1 / max(traitCollection.displayScale, 1)
    }

    @objc private func paint() {
        let palette = ThemeRuntimeState.currentPalette()
        backgroundColor = palette.ui.bgDark
        layer.borderColor = PluginScreenStyle.rule(palette).cgColor
    }
}

/// A static bar with square ends: no animation, the fill sized by layout.
final class PluginScreenProgressBar: UIView {
    let progress: Double
    private let fill = UIView()

    init(progress: Double, fill color: UIColor, track: UIColor) {
        self.progress = progress
        super.init(frame: .zero)
        backgroundColor = track
        fill.backgroundColor = color
        addSubview(fill)
        heightAnchor.constraint(equalToConstant: 3).isActive = true
        setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)
        // The row's element says the percentage.
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        fill.frame = CGRect(x: 0, y: 0, width: bounds.width * progress, height: bounds.height)
    }
}
