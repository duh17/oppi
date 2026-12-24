import UIKit

/// How every plugin page draws its rows: a dense table in the look of the app's Settings pages, the
/// same for every page and every plugin. It reads only a row's kind and fields and SettingsStyle.
///
/// - Each section is an inset-grouped card in Settings' card colour (`SettingsStyle.cardBackground`),
///   with the list's own corners and separator colour, under the system header and over the
///   system footer, as a Settings page draws them. Sections of only notes and documents, and a
///   collection's tiles, stand on the page.
/// - Hairlines run the card's full width between items; an item's open detail keeps its lines at
///   the item's title, so the detail reads as the item's.
/// - Metadata (the status line, counts and percentages) is in the theme's secondary text colour, in
///   the proportional face; counts and times use monospaced digits so their column does not shift.
///   Bars fill in the accent; a row's tone (success, danger…) colours its status and bar.
/// - An item: its title with its count right-aligned on the same line, its subtitle under it, then
///   one line of status, bar and percentage, the percentage under the count.
/// - At the accessibility text sizes a title takes the lines it needs, and what stands beside it at the
///   other sizes (a time, a button, a bar, a value) goes under it.
/// - Flat: fills only, no gradient or material. Nothing animates: only the chat timeline does.
@MainActor
enum PluginScreenStyle {
    /// A row's or a status's `tone` in the theme's colours; nil draws it in the row's own.
    static func tone(_ tone: String?, palette: ThemePalette) -> UIColor? {
        switch tone {
        case "secondary": palette.ui.comment
        case "accent": palette.ui.blue
        case "success": palette.ui.green
        case "warning": palette.ui.orange
        case "danger": palette.ui.red
        default: nil
        }
    }

    /// Non-zero tallies formatted as `value title` in each tally's tone, separated by ` · ` in the
    /// theme's secondary colour. Returns nil when every tally is zero or empty.
    static func talliesText(
        _ tallies: [PluginScreenTally],
        font: UIFont,
        palette: ThemePalette
    ) -> NSAttributedString? {
        let visible = tallies.filter { $0.value > 0 }
        guard !visible.isEmpty else { return nil }
        let digitDescriptor = font.fontDescriptor.addingAttributes([
            .featureSettings: [[
                UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
            ]],
        ])
        let digitFont = UIFont(descriptor: digitDescriptor, size: font.pointSize)
        let separator = NSAttributedString(
            string: " \u{00B7} ",
            attributes: [.font: font, .foregroundColor: palette.ui.comment]
        )
        let result = NSMutableAttributedString()
        for (index, tally) in visible.enumerated() {
            if index > 0 { result.append(separator) }
            let color = tone(tally.tone, palette: palette) ?? palette.ui.fg
            result.append(NSAttributedString(
                string: "\(tally.value)",
                attributes: [.font: digitFont, .foregroundColor: color]
            ))
            result.append(NSAttributedString(
                string: " \(tally.title)",
                attributes: [.font: font, .foregroundColor: color]
            ))
        }
        return result
    }

    /// An item's symbol column and the space after it: where its title starts.
    static var symbolWidth: CGFloat { max(20, ceil(UIFont.scaled(.subheadline).lineHeight)) }
    static let symbolGap: CGFloat = 12

    /// An item row's content insets; with the 44 pt floor, a title alone is still a full row.
    static let itemInsets = NSDirectionalEdgeInsets(top: 11, leading: 0, bottom: 11, trailing: 0)

    /// The space between an item's lines.
    static let lineSpacing: CGFloat = 5

    /// The trailing columns every item lines up on: its count, one width whatever the time it
    /// says; its action's button, one width whatever its title, on its title's line; then one slot
    /// for its chevron or disclosure. In a section where any item has an action, every item keeps
    /// the button's and the chevron's, empty where it has no button or chevron, so the numbers,
    /// the buttons and the chevrons each stand in one column down the card, a detail row's too.
    static let actionWidth: CGFloat = 64
    static let chevronWidth: CGFloat = 22

    /// The count's column: as wide as the widest time it says under 100 hours (`10:03:22`) in its
    /// monospaced digits, so a tick from `0:59` to `1:00`, `59:59` to `1:00:00` or `9:59:59` to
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

    // MARK: - Rows

    /// A row: on its section's card, Settings' card background, pressed while its button is;
    /// off a card (a note under the list), clear.
    static func paintRow(_ cell: UICollectionViewListCell, onCard: Bool) {
        cell.configurationUpdateHandler = { cell, state in
            guard onCard else {
                cell.backgroundConfiguration = .clear()
                return
            }
            var state = state
            if let element = (cell as? SidebarListCell)?.element, !element.isHidden {
                state.isHighlighted = element.isHighlighted
            }
            cell.backgroundConfiguration = SettingsStyle.cardBackground(for: state)
        }
        cell.setNeedsUpdateConfiguration()
    }

    // MARK: - Item

    /// An item: its symbol, title, count and action's button on one line; its subtitle; its status,
    /// bar and percentage. `count` is the page clock's label for `since`, which the caller makes;
    /// `action` the row's own button, and `reservesAction` keeps its column where the row has none.
    /// `icon` is the row's chosen icon (`IconChoiceUIView`, `symbolWidth` square), which leads the
    /// row in the symbol's column instead of its symbol; `image` stands there for the symbol, in its
    /// look. `large`: an accessibility text size.
    static func item(
        _ row: PluginScreenRow, style: SettingsStyle, tone: UIColor?, count: PluginScreenElapsedLabel?,
        action: UIButton? = nil, reservesAction: Bool = false, chevron: UIButton? = nil, icon: UIView? = nil,
        image: UIImage? = nil, large: Bool = false
    ) -> UIView {
        // A name this system does not have keeps its empty column.
        let symbol = image ?? row.symbol.map { UIImage(systemName: $0) ?? UIImage() }
        // A gone item reads dimmed, its title in the quieter colour of its other words.
        let titleColor = row.gone == true ? style.value : style.title
        let title = ControlRowViews.label(row.title, style: .subheadline, weight: .semibold, color: titleColor, lines: large ? 0 : 2)
        if large {
            func line(_ views: [UIView?]) -> UIView {
                ControlRowViews.stack(views.compactMap(\.self) + [ControlRowViews.spacer()], axis: .horizontal, spacing: 8, alignment: .firstBaseline)
            }
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            count?.textColor = style.value
            let lines: [UIView?] = [
                chevron.map { ControlRowViews.stack([title, ControlRowViews.spacer(), $0], axis: .horizontal, spacing: 8, alignment: .firstBaseline) } ?? title,
                row.subtitle.map { ControlRowViews.label($0, style: .footnote, color: style.value) },
                count.map { line([$0]) }, facts(row, style: style, tone: tone, large: true), action.map { line([$0]) },
            ]
            return led(by: icon, symbol: symbol, ControlRowViews.stack(lines.compactMap(\.self), spacing: lineSpacing), style: style)
        }
        var first: [UIView] = [title, ControlRowViews.spacer()]
        if let count {
            count.textColor = style.value
            count.textAlignment = .right
            if !count.isPast {
                let font = UIFont.scaled(.subheadline, monospacedDigits: true)
                count.font = font
                count.widthAnchor.constraint(greaterThanOrEqualToConstant: countWidth(font)).isActive = true
            }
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
            lines.append(ControlRowViews.label(subtitle, style: .footnote, color: style.value))
        }
        if let facts = facts(row, style: style, tone: tone, large: false) {
            // The percentage stands under the count, clear of the button's and chevron's columns.
            if columnsWidth > 0, row.progress != nil {
                let room = UIView()
                room.widthAnchor.constraint(equalToConstant: columnsWidth).isActive = true
                lines.append(ControlRowViews.stack([facts, room], axis: .horizontal, spacing: 0, alignment: .center))
            } else {
                lines.append(facts)
            }
        }
        return led(by: icon, symbol: symbol, ControlRowViews.stack(lines, spacing: lineSpacing), style: style)
    }

    /// An item's `text` after its icon or its symbol, on the title's line, when it has one.
    private static func led(by icon: UIView?, symbol: UIImage?, _ text: UIView, style: SettingsStyle) -> UIView {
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
        guard let symbol else { return text }
        let image = UIImageView(image: symbol)
        image.tintColor = style.value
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
    /// percentage, under the status when `large`; nil when it has neither.
    private static func facts(_ row: PluginScreenRow, style: SettingsStyle, tone: UIColor?, large: Bool) -> UIView? {
        var facts: [UIView] = []
        if let status = row.status {
            let color = tone ?? style.value
            let text = NSMutableAttributedString(string: "● ", attributes: [.font: UIFont.scaled(.caption1, .bold), .foregroundColor: color])
            text.append(NSAttributedString(string: status.text, attributes: [.font: UIFont.scaled(.caption1, .medium), .foregroundColor: color]))
            let label = UILabel()
            label.attributedText = text
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.setContentHuggingPriority(.required, for: .horizontal)
            if row.progress != nil, !large {
                // One column, so the bars after it start at one edge down the card; one line,
                // so a longer status pushes its bar along instead of wrapping.
                label.numberOfLines = 1
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
                label.widthAnchor.constraint(greaterThanOrEqualToConstant: statusColumn).isActive = true
            }
            facts.append(label)
        }
        if let progress = row.progress {
            if row.status == nil, !large {
                // The status's column, empty, so the bar starts where its neighbours' do.
                let column = UIView()
                column.widthAnchor.constraint(equalToConstant: statusColumn).isActive = true
                column.heightAnchor.constraint(equalToConstant: 0).isActive = true
                facts.append(column)
            }
            let value = min(max(progress, 0), 1)
            // Settings' accent on the system's track.
            facts.append(PluginScreenProgressBar(progress: value, fill: tone ?? style.accent, track: .tertiarySystemFill))
            let percent = ControlRowViews.label(
                value.formatted(.percent.precision(.fractionLength(0))), style: .caption1, color: style.value, lines: 1
            )
            percent.textAlignment = .right
            percent.setContentHuggingPriority(.required, for: .horizontal)
            percent.setContentCompressionResistancePriority(.required, for: .horizontal)
            percent.widthAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
            facts.append(percent)
        } else if !facts.isEmpty {
            facts.append(ControlRowViews.spacer())
        }
        guard !facts.isEmpty else { return nil }
        if large, row.status != nil, row.progress != nil {
            let bar = ControlRowViews.stack(Array(facts.dropFirst()), axis: .horizontal, spacing: 10, alignment: .center)
            return ControlRowViews.stack([facts[0], bar], spacing: lineSpacing)
        }
        return ControlRowViews.stack(facts, axis: .horizontal, spacing: 10, alignment: .center)
    }

    // MARK: - Controls and fields

    /// An item's own action: a small bordered button in its tint.
    static func actionConfiguration(title: String, tint: UIColor) -> UIButton.Configuration {
        var configuration = UIButton.Configuration.bordered()
        configuration.buttonSize = .mini
        configuration.title = title
        configuration.titleLineBreakMode = .byClipping
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.scaled(.footnote, .semibold)
            return attributes
        }
        configuration.baseForegroundColor = tint
        configuration.baseBackgroundColor = tint.withAlphaComponent(0.1)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 6, bottom: 5, trailing: 6)
        return configuration
    }

    /// A `value` row: its label and its value trailing; a `mono` one is a key and its value, both
    /// monospaced as the row asks, the key in the secondary colour. `large` puts the value under it.
    static func valueRow(_ row: PluginScreenRow, style: SettingsStyle, large: Bool = false) -> UIView {
        let mono = row.mono == true
        let key = ControlRowViews.label(row.label, style: .subheadline, color: mono ? style.value : style.title, lines: large ? 0 : 1)
        let value = ControlRowViews.label(row.stringValue, style: .subheadline, color: mono ? style.title : style.value)
        if mono {
            key.font = .scaledMonospaced(.subheadline)
            value.font = .scaledMonospaced(.subheadline)
        } else {
            value.font = .scaled(.subheadline, monospacedDigits: true)
        }
        if large { return ControlRowViews.stack([key, value], spacing: lineSpacing) }
        value.textAlignment = .right
        key.setContentHuggingPriority(.required, for: .horizontal)
        key.setContentCompressionResistancePriority(.required, for: .horizontal)
        return ControlRowViews.stack([key, value], axis: .horizontal, spacing: 12, alignment: .firstBaseline)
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
