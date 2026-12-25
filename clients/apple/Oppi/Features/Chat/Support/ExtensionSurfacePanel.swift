import UIKit

enum ExtensionStripPillMetrics {
    /// At compact width (iPhone, a narrow pane): close to the composer's toolbar pill
    /// (`ComposerToolbarPillButton`, about 21 pt), so a strip pill above the composer reads as the
    /// same family instead of a second, larger control.
    static let visualHeight: CGFloat = 28
    static let horizontalPadding: CGFloat = 10
    static let verticalPadding: CGFloat = 5
    /// At regular width (iPad full screen, Mac) the pill draws a little larger, its text and
    /// icons one Dynamic Type step up (`textStyle(_:regular:)`).
    static let regularVisualHeight: CGFloat = 34
    static let regularHorizontalPadding: CGFloat = 12
    static let regularVerticalPadding: CGFloat = 7
    /// The smallest touch area every strip pill answers across, wide and tall, however small it
    /// draws (the HIG's 44 pt). The row stays as short as the pills, so the band overhangs it;
    /// see `ExtensionStripPillHitBand`.
    static let hitSide: CGFloat = 44

    /// The text style a pill drawn at `style` at compact width uses: at regular width, one
    /// Dynamic Type step larger.
    static func textStyle(_ style: UIFont.TextStyle, regular: Bool) -> UIFont.TextStyle {
        guard regular else { return style }
        return switch style {
        case .caption2: .caption1
        case .caption1: .footnote
        case .footnote: .subheadline
        case .subheadline: .callout
        case .callout: .body
        default: style
        }
    }
}

/// Hit-testing for every view between a strip pill and the first ancestor whose bounds already
/// hold the pill's touch band. A superview's bounds stop hit-testing, so a band that overhangs a
/// short row would take no touches unless each view on that path answers through `hitTest`.
enum ExtensionStripPillHitBand {
    /// How far a pill's band reaches past the row it sits in.
    static let overhang = (ExtensionStripPillMetrics.hitSide - ExtensionStripPillMetrics.visualHeight) / 2

    /// UIKit's hit-test with two changes. A point up to `overhang` above or below `view` still
    /// reaches a descendant that claims it, but never `view` itself, so the band takes no touch
    /// from what lies around it. And a subview whose own bounds hold the point is asked before one
    /// whose band only reaches it: where a band overlaps another view, the nearer view wins.
    @MainActor
    static func hitTest(_ point: CGPoint, in view: UIView, with event: UIEvent?) -> UIView? {
        guard view.isUserInteractionEnabled, !view.isHidden, view.alpha >= 0.01 else { return nil }
        let inside = view.point(inside: point, with: event)
        guard inside || view.bounds.insetBy(dx: 0, dy: -overhang).contains(point) else { return nil }
        let subviews = view.subviews.reversed().map { ($0, $0.convert(point, from: view)) }
        for (subview, local) in subviews where subview.bounds.contains(local) {
            if let hit = subview.hitTest(local, with: event) { return hit }
        }
        for (subview, local) in subviews where !subview.bounds.contains(local) {
            if let hit = subview.hitTest(local, with: event) { return hit }
        }
        return inside ? view : nil
    }
}

/// A stack on the path from strip pills to the view that holds their band.
final class ExtensionStripPillHitBandStackView: UIStackView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        ExtensionStripPillHitBand.hitTest(point, in: self, with: event)
    }
}

/// A plain container on the path from strip pills to the view that holds their band.
final class ExtensionStripPillHitBandView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        ExtensionStripPillHitBand.hitTest(point, in: self, with: event)
    }
}

/// A strip's horizontal scroller, on the path from its pills to the view that holds their band.
final class ExtensionStripPillHitBandScrollView: UIScrollView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        ExtensionStripPillHitBand.hitTest(point, in: self, with: event)
    }
}

enum ExtensionNativeSurfaceLayout {
    static let expandedMaxHeight: CGFloat = 260
}

// MARK: - Surfaces

/// The `.elevatedPanel` themed surface behind a strip pill (capsule) or a
/// drawer (rounded, with the panel shadow): Liquid Glass, the role's fill over
/// it, its hairline, and an optional active stroke. Paints only; put it behind
/// the content and pin it to the content's edges.
final class ElevatedSurfaceView: UIView {
    enum Shape {
        case capsule
        case rounded(CGFloat)
    }

    private let shape: Shape
    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let activeStroke = CAShapeLayer()

    /// Drawers cast the panel shadow; pills do not.
    init(shape: Shape, castsShadow: Bool = false) {
        self.shape = shape
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        glass.clipsToBounds = true
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        activeStroke.fillColor = UIColor.clear.cgColor
        activeStroke.lineWidth = 1
        layer.addSublayer(activeStroke)
        if castsShadow {
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.18
            layer.shadowRadius = 10
            layer.shadowOffset = CGSize(width: 0, height: 2)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `active` strokes the shape at 45% over the hairline (an expanded pill).
    func apply(palette: ThemePalette, active: UIColor? = nil) {
        let style = ThemeSurfaceStyle.resolve(.elevatedPanel, palette: palette)
        glass.contentView.backgroundColor = style.fill
        glass.layer.borderColor = style.stroke?.cgColor
        glass.layer.borderWidth = style.strokeLineWidth
        activeStroke.strokeColor = active?.withAlphaComponent(0.45).cgColor
        activeStroke.isHidden = active == nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius: CGFloat = switch shape {
        case .capsule: bounds.height / 2
        case .rounded(let radius): radius
        }
        glass.layer.cornerRadius = radius
        glass.layer.cornerCurve = .continuous
        let path = UIBezierPath(roundedRect: bounds, cornerRadius: radius)
        activeStroke.path = path.cgPath
        activeStroke.frame = bounds
        if layer.shadowOpacity > 0 {
            layer.shadowPath = path.cgPath
        }
    }
}

/// A drawer under the strip: the glass panel with the panel shadow, and its
/// content in a column 12pt in from every edge.
class ExtensionDrawerPanelView: UIView {
    let surface = ElevatedSurfaceView(shape: .rounded(18), castsShadow: true)
    let stack = UIStackView()
    private lazy var stackLeading = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
    private lazy var stackTrailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)

    init(spacing: CGFloat) {
        super.init(frame: .zero)
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = spacing
        for view in [surface, stack] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            stackLeading,
            stackTrailing,
        ])
    }

    /// A body that brings its own side margins (a plugin page's sheets) spans the drawer's width,
    /// so it is not inset twice.
    func spansWidth() {
        stackLeading.constant = 0
        stackTrailing.constant = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// A drawer body that hugs its content up to `maxHeight` and scrolls past it.
/// The height is all constraints, so a drawer measures in one pass.
final class CappedScrollView: UIView {
    let scrollView = UIScrollView()
    /// Whether the content is taller than the cap, so the viewport scrolls it.
    private(set) var overflows = false
    private var maxHeightConstraint: NSLayoutConstraint?
    /// The cap; a change lays the viewport out again.
    var maxHeight: CGFloat {
        get { maxHeightConstraint?.constant ?? 0 }
        set {
            guard newValue != maxHeightConstraint?.constant else { return }
            maxHeightConstraint?.constant = newValue
        }
    }

    init(content: UIView, maxHeight: CGFloat) {
        super.init(frame: .zero)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsVerticalScrollIndicator = true
        scrollView.keepsContentOutOfEnclosingEdgeEffects()
        addSubview(scrollView)
        content.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(content)
        // Below the content's own compression resistance: the viewport hugs
        // the content, never squeezes it.
        let hug = scrollView.frameLayoutGuide.heightAnchor.constraint(equalTo: content.heightAnchor)
        hug.priority = .defaultLow - 1
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            content.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            hug,
        ])
        let cap = scrollView.frameLayoutGuide.heightAnchor.constraint(lessThanOrEqualToConstant: maxHeight)
        cap.isActive = true
        maxHeightConstraint = cap
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The scroll view sizes its content in its own layout pass, which runs after this view's
        // `super` returns: read a stale size and a body that overflows would never scroll.
        scrollView.layoutIfNeeded()
        let canScroll = scrollView.contentSize.height > scrollView.bounds.height + 0.5
        scrollView.isScrollEnabled = canScroll
        scrollView.alwaysBounceVertical = canScroll
        overflows = canScroll
        let maxOffset = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        if scrollView.contentOffset.y > maxOffset + 0.5 {
            scrollView.contentOffset.y = maxOffset
        }
    }
}

/// Labels for the strip and drawers, scaled for Dynamic Type.
@MainActor
enum ExtensionChromeFont {
    static func label(
        _ style: UIFont.TextStyle,
        _ weight: UIFont.Weight = .regular,
        lines: Int = 1
    ) -> UILabel {
        let label = UILabel()
        label.font = .scaled(style, weight)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = lines
        return label
    }
}

/// A capsule strip pill: content in a row over the pill surface, at least
/// `ExtensionStripPillMetrics.visualHeight` tall at compact width and `regularVisualHeight` at
/// regular width. Its text and icons (`scalesWithPill`) follow Dynamic Type, one step larger at
/// regular width.
class ExtensionStripPillControl: UIControl {
    let row = UIStackView()
    let surface = ElevatedSurfaceView(shape: .capsule)
    private lazy var minimumHeight = heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
    private lazy var paddings = [
        row.leadingAnchor.constraint(equalTo: leadingAnchor),
        trailingAnchor.constraint(equalTo: row.trailingAnchor),
    ]
    private lazy var verticalPaddings: [NSLayoutConstraint] = {
        let fit = row.topAnchor.constraint(equalTo: topAnchor)
        fit.priority = .defaultHigh
        return [row.topAnchor.constraint(greaterThanOrEqualTo: topAnchor), fit]
    }()
    private var scaledParts: [(view: UIView, style: UIFont.TextStyle, weight: UIFont.Weight)] = []
    private var isRegular: Bool { AdaptiveWidth.isWide(traitCollection) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .button
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 7
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate(paddings + verticalPaddings + [
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            minimumHeight,
        ])
        applyWidthClass()
        let traits: [UITrait] = [UITraitHorizontalSizeClass.self, UITraitPreferredContentSizeCategory.self]
        registerForTraitChanges(traits) { (pill: Self, _: UITraitCollection) in pill.applyWidthClass() }
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        addAction(UIAction { [weak self] _ in self?.dimForPress() }, for: .touchDown)
        for event: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel] {
            addAction(UIAction { [weak self] _ in self?.alpha = 1 }, for: event)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func dimForPress() {
        alpha = 0.7
    }

    /// Draws `view` (a label, a symbol's image view, or a working mark) at `style` and `weight`,
    /// following Dynamic Type and one step larger at regular width. Set a symbol's image with no
    /// configuration of its own; the view's `preferredSymbolConfiguration` sizes it.
    func scalesWithPill(_ view: UIView, _ style: UIFont.TextStyle, _ weight: UIFont.Weight = .regular) {
        scaledParts.append((view, style, weight))
        restyle(view, style, weight)
    }

    private func restyle(_ view: UIView, _ style: UIFont.TextStyle, _ weight: UIFont.Weight) {
        let style = ExtensionStripPillMetrics.textStyle(style, regular: isRegular)
        switch view {
        case let mark as WorkingMarkView: mark.textStyle = style
        case let label as UILabel: label.font = .scaled(style, weight)
        case let image as UIImageView: image.preferredSymbolConfiguration = .init(font: .scaled(style, weight))
        default: break
        }
    }

    private func applyWidthClass() {
        let metrics = ExtensionStripPillMetrics.self
        let regular = isRegular
        minimumHeight.constant = regular ? metrics.regularVisualHeight : metrics.visualHeight
        for padding in paddings {
            padding.constant = regular ? metrics.regularHorizontalPadding : metrics.horizontalPadding
        }
        for padding in verticalPaddings {
            padding.constant = regular ? metrics.regularVerticalPadding : metrics.verticalPadding
        }
        for part in scaledParts { restyle(part.view, part.style, part.weight) }
        pillScaleDidChange()
    }

    /// Hook for subclasses whose attributed text tracks the scaled fonts.
    func pillScaleDidChange() {}

    /// A pill draws small, but touches land across at least a `hitSide` square centred on it.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let side = ExtensionStripPillMetrics.hitSide
        let dx = max(0, (side - bounds.width) / 2)
        let dy = max(0, (side - bounds.height) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }

    override func accessibilityActivate() -> Bool {
        sendActions(for: .touchUpInside)
        return true
    }
}

// MARK: - Strip entries

extension String {
    var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var extensionSurfaceWords: [String] {
        lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    func hasExtensionSurfaceWordPrefix(_ prefix: String) -> Bool {
        let words = extensionSurfaceWords
        let prefixWords = prefix.extensionSurfaceWords
        guard !words.isEmpty, !prefixWords.isEmpty, words.count >= prefixWords.count else {
            return false
        }
        return Array(words.prefix(prefixWords.count)) == prefixWords
    }

    var extensionAccessibilityIdentifierComponent: String {
        let raw = lowercased().map { character -> Character in
            character.isLetter || character.isNumber ? character : "-"
        }
        let collapsed = String(raw)
            .split(separator: "-")
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "widget" : collapsed
    }
}

extension Optional where Wrapped == String {
    var trimmedNonEmpty: String? { self?.trimmedNonEmpty }
}

private extension ExtensionSurfacePlacementGroup {
    var accessibilityIdentifierComponent: String {
        switch self {
        case .aboveEditor: "aboveEditor"
        case .belowEditor: "belowEditor"
        }
    }
}

// MARK: - Strip pill

/// One extension entry's pill: a tone dot (or the entry's icon), title, subtitle, media hint, and a
/// disclosure chevron.
private final class ExtensionSurfaceStripPill: ExtensionStripPillControl {
    private let marker = UIImageView()
    private let dot = UIView()
    /// The tone dot's place while the surface's most urgent row is running: the chat's spinning working mark.
    private let workingMark = WorkingMarkView(textStyle: .caption1, inChat: true)
    private let titleLabel = ExtensionChromeFont.label(.caption1, .semibold)
    private let subtitleLabel = ExtensionChromeFont.label(.caption2, .semibold)
    private let mediaLabel = ExtensionChromeFont.label(.caption2, .semibold)
    private let chevron = UIImageView()
    private lazy var subtitleWidthCap = subtitleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 150)
    private var appliedTallies: [PluginScreenTally] = []
    private var appliedTalliesTrailing: String?
    private var appliedPalette: ThemePalette?
    var onTap: (() -> Void)?
    /// Open in Pane (`ExtensionPanelPillRole.openInPane`): the pill's menu and its accessibility action.
    var openInPane: (() -> Void)? {
        didSet {
            isContextMenuInteractionEnabled = openInPane != nil
            accessibilityCustomActions = ExtensionPanelPillRole.accessibilityActions(openInPane)
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        dot.layer.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.lineBreakMode = .byTruncatingTail
        mediaLabel.accessibilityIdentifier = "chat.messageQueue.widget.media"
        workingMark.isHidden = true
        for view in [marker, dot, workingMark, titleLabel, subtitleLabel, mediaLabel, chevron] {
            row.addArrangedSubview(view)
        }
        scalesWithPill(marker, .caption1, .bold)
        // Bold like the pill's other icons, so the mark does not read fainter than they do.
        workingMark.symbolWeight = .bold
        scalesWithPill(workingMark, .caption1)
        scalesWithPill(titleLabel, .caption1, .semibold)
        scalesWithPill(subtitleLabel, .caption2, .semibold)
        scalesWithPill(mediaLabel, .caption2, .semibold)
        scalesWithPill(chevron, .caption2, .bold)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            subtitleWidthCap,
        ])
        addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)
    }

    override func pillScaleDidChange() {
        guard !appliedTallies.isEmpty, let palette = appliedPalette else { return }
        subtitleLabel.attributedText = Self.talliesSubtitleText(
            tallies: appliedTallies,
            trailing: appliedTalliesTrailing,
            font: subtitleLabel.font,
            palette: palette
        )
    }

    private static func talliesSubtitleText(
        tallies: [PluginScreenTally],
        trailing: String?,
        font: UIFont,
        palette: ThemePalette
    ) -> NSAttributedString? {
        guard let base = PluginScreenStyle.talliesText(tallies, font: font, palette: palette) else { return nil }
        guard let trailing, !trailing.isEmpty else { return base }
        let combined = NSMutableAttributedString(attributedString: base)
        let monoFont = UIFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .semibold)
        combined.append(NSAttributedString(
            string: " \u{00B7} \(trailing)",
            attributes: [.font: monoFont, .foregroundColor: palette.ui.comment]
        ))
        return combined
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        openInPane.map(ExtensionPanelPillRole.menu)
    }

    func apply(
        _ entry: ExtensionSurfaceStripEntry,
        isActive: Bool,
        inPane: Bool = false,
        placement: ExtensionSurfacePlacementGroup,
        palette: ThemePalette
    ) {
        let tone = entry.stateTone.color(palette)
        if let icon = entry.leadingIcon {
            marker.image = .chatIcon(icon)
            marker.tintColor = tone
            marker.isHidden = false
            dot.isHidden = true
        } else {
            dot.backgroundColor = tone
            dot.isHidden = false
            marker.isHidden = true
        }
        let working = entry.leadingIcon == nil && entry.stateTone == .running
        if working {
            dot.isHidden = true
            workingMark.apply(palette: palette)
        }
        workingMark.isHidden = !working
        titleLabel.text = entry.title
        titleLabel.textColor = palette.ui.fg
        let subtitle = entry.subtitle?.trimmedNonEmpty
        let trailing = entry.talliesTrailingDetail?.trimmedNonEmpty
        if !entry.tallies.isEmpty,
           let attributed = Self.talliesSubtitleText(
               tallies: entry.tallies, trailing: trailing, font: subtitleLabel.font, palette: palette
           ) {
            appliedTallies = entry.tallies
            appliedTalliesTrailing = trailing
            appliedPalette = palette
            subtitleWidthCap.isActive = false
            subtitleLabel.attributedText = attributed
            subtitleLabel.isHidden = false
        } else {
            appliedTallies = []
            appliedTalliesTrailing = nil
            appliedPalette = nil
            subtitleWidthCap.isActive = true
            subtitleLabel.attributedText = nil
            subtitleLabel.text = subtitle
            subtitleLabel.textColor = palette.ui.comment
            subtitleLabel.isHidden = subtitle == nil
        }
        let media = entry.mediaSubtitle?.trimmedNonEmpty
        mediaLabel.text = media
        mediaLabel.textColor = palette.ui.fg
        mediaLabel.isHidden = media == nil
        chevron.image = UIImage(systemName: isActive ? "chevron.down" : "chevron.right")
        chevron.tintColor = palette.ui.comment
        surface.apply(palette: palette, active: isActive ? tone : nil)

        accessibilityIdentifier = "extension-strip-\(placement.accessibilityIdentifierComponent)-pill-\(entry.identifierSuffix)"
        isAccessibilityElement = true
        accessibilityLabel = inPane
            ? "\(entry.title) \(entry.kindLabel)"
            : "\(isActive ? "Collapse" : "Expand") \(entry.title) \(entry.kindLabel)"
        let state = inPane ? String(localized: "Shown in Pane") : (isActive ? "Expanded" : "Collapsed")
        let parts = [subtitle, media].compactMap(\.self)
        accessibilityValue = parts.isEmpty ? state : parts.joined(separator: " • ")
    }
}

// MARK: - Drawer

/// The expanded body of one strip entry, under the strip: a header with the
/// entry's title and a collapse button, then the entry's content.
private final class ExtensionSurfaceDrawerView: ExtensionDrawerPanelView {
    let entryID: String
    /// The entry as last applied; same id, newer values.
    private var entry: ExtensionSurfaceStripEntry
    private let placement: ExtensionSurfacePlacementGroup
    var actions: ExtensionSurfaceDrawerActions
    private let mediaLabel = ExtensionChromeFont.label(.caption1, .semibold)
    private let collapseButton = MinimumHitTargetButton(type: .custom)
    /// The way to the whole surface: full screen on a narrow screen, the attached leaf beside the
    /// chat on a wide one. Shown for a native or widget body.
    private let fullScreenButton = MinimumHitTargetButton(type: .custom)
    /// The full-screen button as an icon, the collapse button's size: at accessibility sizes its
    /// words would not fit beside the collapse button, so they are only its spoken label.
    private lazy var fullScreenIconWidth = fullScreenButton.widthAnchor.constraint(equalToConstant: 32)
    private var nativeViewport: ExtensionNativeBlockScrollView?
    /// The rounded well around a status or native body.
    private var inset: UIView?
    private var bodyLabel: UILabel?
    private var statusKeyLabel: UILabel?
    private var messageQueue: MessageQueueView?
    /// A chat view's page.
    private var chatViewBody: ChatViewDrawerBody?
    /// A chat view's way to its page's own screen: full screen, or the chat's side pane where it
    /// has one. Its page draws it at the end of its first header line, after that section's fold
    /// chevron and the chevron's size; the pill collapses the drawer.
    private let chatViewOpenButton = MinimumHitTargetButton(type: .custom)
    private var shownChatView: ChatViewPill?
    private var adoptedWidth: CGFloat = 0
    var onCollapse: (() -> Void)?

    init(
        entry: ExtensionSurfaceStripEntry,
        placement: ExtensionSurfacePlacementGroup,
        actions: ExtensionSurfaceDrawerActions
    ) {
        self.entryID = entry.id
        self.entry = entry
        self.placement = placement
        self.actions = actions
        super.init(spacing: 10)
        let placementID = placement.accessibilityIdentifierComponent
        accessibilityIdentifier = "extension-strip-\(placementID)-drawer-\(entry.identifierSuffix)"

        // The pill right above already shows the entry's title and subtitle: the header says only
        // what the pill does not.
        let titles = UIStackView(arrangedSubviews: [mediaLabel])
        titles.axis = .vertical
        titles.alignment = .leading
        collapseButton.layer.cornerRadius = 16
        collapseButton.accessibilityIdentifier = "extension-strip-\(placementID)-drawer-collapse"
        collapseButton.accessibilityLabel = "Collapse \(entry.title) \(entry.kindLabel)"
        collapseButton.addAction(UIAction { [weak self] _ in self?.onCollapse?() }, for: .touchUpInside)
        fullScreenButton.layer.cornerRadius = 16
        fullScreenButton.isHidden = !entry.supportsFullScreen
        fullScreenButton.accessibilityIdentifier = "extension.strip.fullScreen.\(placementID)"
        fullScreenButton.addAction(UIAction { [weak self] _ in self?.openFullScreen() }, for: .touchUpInside)
        if case .chatView = entry {
            // A chat view's page is the whole drawer: its open button sits at the end of the page's
            // first header line, part of the page, so it scrolls away with its rows and never
            // covers one. The pill collapses the drawer.
            spansWidth()
            chatViewOpenButton.setContentHuggingPriority(.required, for: .horizontal)
            chatViewOpenButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            chatViewOpenButton.addAction(UIAction { [weak self] _ in self?.openChatView() }, for: .primaryActionTriggered)
        } else {
            let header = UIStackView(arrangedSubviews: [titles, fullScreenButton, collapseButton])
            header.axis = .horizontal
            header.alignment = .top
            header.spacing = 10
            stack.addArrangedSubview(header)
        }
        NSLayoutConstraint.activate([
            collapseButton.widthAnchor.constraint(equalToConstant: 32),
            collapseButton.heightAnchor.constraint(equalToConstant: 32),
            fullScreenButton.heightAnchor.constraint(equalToConstant: 32),
        ])
        for button in [fullScreenButton, collapseButton] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        buildContent()
        if entry.supportsFullScreen {
            accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Open Full Screen")) { [weak self] _ in
                    self?.openFullScreen()
                    return true
                },
            ]
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func buildContent() {
        switch entry {
        case .title:
            let label = ExtensionChromeFont.label(.caption1, lines: 0)
            stack.addArrangedSubview(label)
            bodyLabel = label
        case .status:
            let keyLabel = ExtensionChromeFont.label(.caption2, .semibold)
            keyLabel.setContentHuggingPriority(.required, for: .horizontal)
            keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            let textLabel = ExtensionChromeFont.label(.caption1, lines: 0)
            let row = UIStackView(arrangedSubviews: [keyLabel, textLabel])
            row.axis = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 8
            let box = Self.subtleInset(row, padding: 10)
            box.isAccessibilityElement = true
            stack.addArrangedSubview(box)
            inset = box
            statusKeyLabel = keyLabel
            bodyLabel = textLabel
        case .native, .widget:
            // The drawer is the container: its blocks sit on it with no second box. A terminal
            // block draws its own inset.
            let viewport = ExtensionNativeBlockScrollView()
            nativeViewport = viewport
            stack.addArrangedSubview(viewport)
        case .messageQueue:
            let queue = MessageQueueView(presentation: .drawer)
            queue.onOpenMessage = { [weak self] item in self?.openQueuedMessage(item) }
            queue.onOpenContextItem = { [weak self] item, sourceView in self?.openQueuedPlace(item, from: sourceView) }
            messageQueue = queue
            stack.addArrangedSubview(queue)
        case .chatView:
            let body = ChatViewDrawerBody()
            chatViewBody = body
            stack.addArrangedSubview(body)
        }
    }

    /// Leaving the strip: a chat view's page leaves the chat with it.
    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        if newSuperview == nil { chatViewBody?.unmount() }
    }

    private static func subtleInset(_ content: UIView, padding: CGFloat) -> UIView {
        let box = UIView()
        box.layer.cornerRadius = 12
        box.layer.cornerCurve = .continuous
        box.layer.borderWidth = 0.5
        box.clipsToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: padding),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -padding),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: padding),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -padding),
        ])
        return box
    }

    func apply(
        _ entry: ExtensionSurfaceStripEntry,
        themeID: ThemeID,
        messageQueue configuration: MessageQueueSurfaceConfiguration?,
        sessionLiveTails: [String: ConversationChildTail]
    ) {
        self.entry = entry
        let palette = themeID.palette
        surface.apply(palette: palette)
        let media = entry.mediaSubtitle?.trimmedNonEmpty
        mediaLabel.text = media
        mediaLabel.textColor = palette.ui.fg
        mediaLabel.isHidden = media == nil
        var buttonConfiguration = UIButton.Configuration.plain()
        buttonConfiguration.image = UIImage.scaledSymbol("chevron.up", style: .caption1, weight: .bold, color: palette.ui.comment)
        buttonConfiguration.background.backgroundColor = palette.ui.fg.withAlphaComponent(0.04)
        buttonConfiguration.background.cornerRadius = 16
        buttonConfiguration.contentInsets = .zero
        collapseButton.configuration = buttonConfiguration
        let opensBeside = actions.readerOpensBeside
        let iconOnly = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let fullScreenSymbol = opensBeside ? "sidebar.trailing" : "arrow.up.left.and.arrow.down.right"
        var fullScreen = buttonConfiguration
        // Icon only, the symbol keeps the size that fits the 32 pt circle.
        fullScreen.image = iconOnly
            ? UIImage(
                systemName: fullScreenSymbol,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)
            )?.withTintColor(palette.ui.comment, renderingMode: .alwaysOriginal)
            : UIImage.scaledSymbol(fullScreenSymbol, style: .caption1, weight: .bold, color: palette.ui.comment)
        let fullScreenTitle = opensBeside ? String(localized: "Show in Sidebar") : String(localized: "Full Screen")
        fullScreen.title = iconOnly ? nil : fullScreenTitle
        fullScreenButton.accessibilityLabel = fullScreenTitle
        fullScreenIconWidth.isActive = iconOnly
        fullScreen.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.scaled(.caption1, .semibold)
            attributes.foregroundColor = palette.ui.comment
            return attributes
        }
        fullScreen.imagePadding = 5
        fullScreen.contentInsets = iconOnly
            ? .zero
            : NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 12)
        fullScreenButton.configuration = fullScreen
        inset?.backgroundColor = palette.ui.fg.withAlphaComponent(0.035)
        inset?.layer.borderColor = palette.ui.fg.withAlphaComponent(0.08).cgColor
        bodyLabel?.textColor = palette.ui.fg
        statusKeyLabel?.textColor = palette.ui.comment
        let placementID = placement.accessibilityIdentifierComponent
        let context = ExtensionNativeBlockContext(
            themeID: themeID,
            linkContext: actions.linkContext,
            onOpenURL: actions.onOpenURL,
            sessionLiveTails: sessionLiveTails,
            sessionMenu: actions.sessionMenu,
            inChat: true
        )
        switch entry {
        case .native(let nativeSurface, _):
            nativeViewport?.update(
                content: ExtensionNativeBlockContent(surface: nativeSurface.surface),
                context: context,
                sizing: .capped(maxHeight: ExtensionNativeSurfaceLayout.expandedMaxHeight),
                contentInsets: NSDirectionalEdgeInsets(),
                spacing: 10,
                accessibilityIdentifier: "extension-native-surface-\(entry.identifierSuffix)-viewport",
                onDoubleTap: nil
            )
        case .widget(let widget, _, _):
            nativeViewport?.update(
                content: .terminalLines(widget.lines),
                context: context,
                sizing: .capped(maxHeight: ExtensionNativeSurfaceLayout.expandedMaxHeight),
                contentInsets: NSDirectionalEdgeInsets(),
                spacing: 10,
                accessibilityIdentifier: "extension-strip-\(placementID)-terminal-\(entry.identifierSuffix)",
                onDoubleTap: nil
            )
        case .messageQueue:
            if let configuration {
                messageQueue?.apply(configuration, themeID: themeID)
            }
            messageQueue?.isHidden = configuration == nil
        case .chatView(let pill, _):
            let host = actions.chatViews
            shownChatView = pill
            styleChatViewOpenButton(beside: host?.opensBeside() ?? false, palette: palette)
            chatViewBody?.apply(pill, host: host, controls: chatViewOpenButton) { [weak self] in self?.onCollapse?() }
        case .title(let title):
            bodyLabel?.text = title
        case .status(_, let key, let text):
            statusKeyLabel?.text = key
            bodyLabel?.text = text
            inset?.accessibilityLabel = "\(key), \(text)"
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Blocks whose height follows the width measure at the width they get.
        guard let nativeViewport, nativeViewport.bounds.width > 0,
              abs(nativeViewport.bounds.width - adoptedWidth) > 0.5 else { return }
        adoptedWidth = nativeViewport.bounds.width
        nativeViewport.adoptLayoutWidth(adoptedWidth)
        nativeViewport.contentDidChange()
    }

    /// The chat view's open button: a glyph the fold chevron's size and colour, which stands beside
    /// it on the page's first header line. Its identifier and label say where it opens; a tap and
    /// VoiceOver's activation run the same action.
    private func styleChatViewOpenButton(beside: Bool, palette: ThemePalette) {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(
            systemName: beside ? "sidebar.trailing" : "arrow.up.left.and.arrow.down.right",
            withConfiguration: ListHeaderCell.symbolConfiguration
        )
        configuration.baseForegroundColor = palette.ui.comment
        configuration.contentInsets = .zero
        chatViewOpenButton.configuration = configuration
        chatViewOpenButton.accessibilityIdentifier = beside ? "chatView.menu.openInPane" : "chatView.menu.fullScreen"
        chatViewOpenButton.accessibilityLabel = beside ? String(localized: "Open in Side Pane") : String(localized: "Open Full Screen")
    }

    private func openChatView() {
        guard let shownChatView else { return }
        actions.chatViews?.open(shownChatView)
    }

    /// Opens the whole surface. Beside the chat it opens in its panel pane and the drawer closes,
    /// so the content shows once; on a narrow screen it opens full screen.
    private func openFullScreen() {
        defer { if actions.readerOpensBeside { onCollapse?() } }
        if actions.readerOpensBeside, let id = entry.panelSurfaceId, let openPanel = actions.openPanel {
            openPanel(id)
            return
        }
        switch entry {
        case .native(let nativeSurface, _):
            let id = nativeSurface.surface.id
            var liveSurface: (@MainActor () -> ExtensionUINativeSurface?)?
            if let lookup = actions.liveSurface {
                liveSurface = { lookup(id) }
            }
            actions.openReader(.extensionNative(ExtensionNativeReaderContent(
                surface: nativeSurface.surface,
                identifierSuffix: entry.identifierSuffix,
                title: entry.title,
                subtitle: entry.subtitle,
                linkContext: actions.linkContext,
                onOpenURL: actions.onOpenURL,
                sessionMenu: actions.sessionMenu,
                liveSurface: liveSurface
            )))
        case .widget(let widget, _, _):
            actions.openReader(.document(
                content: .terminal(content: widget.lines.joined(separator: "\n"), command: nil)
            ))
        case .title, .status, .messageQueue, .chatView:
            break
        }
    }

    /// A queued message in the reader, rendered as the Markdown it will send.
    /// A queued message's card opens its place as the sent message's card will.
    private func openQueuedPlace(_ item: PromptContextItem, from sourceView: UIView) {
        let link = actions.linkContext
        guard let request = item.openRequest(
            serverID: link.serverID,
            workspaceID: link.workspaceID,
            sessionID: link.sessionID ?? ""
        ) else { return }
        AppRootEnvironment.near(sourceView)?.opener.follow(request)
    }

    private func openQueuedMessage(_ item: MessageQueueItem) {
        actions.openReader(.document(content: .markdown(
            content: item.shownMessage,
            filePath: nil,
            resourceAccess: actions.linkContext.markdownResourceAccess
        )))
    }
}

// MARK: - Panel

/// An extension placement's strip of pills and, while one is expanded, its
/// drawer. Above the composer the strip also carries the chat's own leading
/// pills (review comments, now playing) and trailing notification chip. Its strip scrolls
/// edge to edge with the pills inset `edgeInset`, so a cut pill reads as more to scroll.
final class ExtensionSurfacePanelView: UIView {
    static let edgeInset: CGFloat = 16
    struct Content {
        var surface: ExtensionSurfaceState
        var messageQueue: MessageQueueSurfaceConfiguration?
        var themeID: ThemeID
        /// A new id collapses the expanded entry.
        var collapseRequestID: Int
        /// Busy child sessions' live tails by session id, shown under drawer rows that link
        /// to them. Empty while no drawer is expanded.
        var sessionLiveTails: [String: ConversationChildTail] = [:]
        /// The surface the chat's panel pane shows: its pill draws selected, and a tap on it
        /// focuses the pane instead of opening the drawer.
        var paneSurfaceId: String?
        /// The chat's views (`ChatViewIndex`), after its surfaces, in the index's order.
        var chatViews: [ChatViewPill] = []
        /// The chat views whose pill opens the pane beside the chat rather than the drawer.
        var chatViewsOpeningPane: Set<String> = []
        /// A question waits for its answer: entries it leaves out are not gone, so the open drawer
        /// comes back after it.
        var isAskPending = false
        /// The question is unfolded: it takes the open drawer's place.
        var hidesDrawer = false
    }

    let placement: ExtensionSurfacePlacementGroup
    var actions: ExtensionSurfaceDrawerActions
    /// An entry expanded (true) or collapsed (false).
    var onExpandedEntryChange: ((Bool) -> Void)?

    private let stripScroll: UIScrollView = ExtensionStripPillHitBandScrollView()
    private let stripRow: UIStackView = ExtensionStripPillHitBandStackView()
    private let stack: UIStackView = ExtensionStripPillHitBandStackView()
    private var leadingViews: [UIView] = []
    private var trailingViews: [UIView] = []
    private var pills: [String: ExtensionSurfaceStripPill] = [:]
    private var drawer: ExtensionSurfaceDrawerView?
    private let drawerSlot = UIStackView() // The drawer, inset `edgeInset`.
    private var expandedEntryID: String?
    /// The open drawer and the gap above it, in this panel's laid-out height; 0 while collapsed.
    var openDrawerHeight: CGFloat { drawerSlot.isHidden ? 0 : drawerSlot.frame.height + stack.spacing }
    private var lastCollapseRequestID: Int?
    private var lastContent: Content?
    /// The strip's one clock: it runs once a second while a chat view's pill counts, in the window.
    private var clock: Timer?

    init(placement: ExtensionSurfacePlacementGroup, actions: ExtensionSurfaceDrawerActions) {
        self.placement = placement
        self.actions = actions
        super.init(frame: .zero)
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        stripScroll.showsHorizontalScrollIndicator = false
        stripScroll.alwaysBounceVertical = false
        stripScroll.contentInsetAdjustmentBehavior = .never
        stripScroll.accessibilityIdentifier = "extension-strip-\(placement.accessibilityIdentifierComponent)-collapsed"
        stripRow.axis = .horizontal
        stripRow.alignment = .center
        stripRow.spacing = 8
        stripRow.translatesAutoresizingMaskIntoConstraints = false
        stripScroll.addSubview(stripRow)
        stack.addArrangedSubview(stripScroll)
        drawerSlot.isLayoutMarginsRelativeArrangement = true
        drawerSlot.directionalLayoutMargins = .init(top: 0, leading: Self.edgeInset, bottom: 0, trailing: Self.edgeInset)
        drawerSlot.isHidden = true
        stack.addArrangedSubview(drawerSlot)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stripRow.topAnchor.constraint(equalTo: stripScroll.contentLayoutGuide.topAnchor),
            stripRow.bottomAnchor.constraint(equalTo: stripScroll.contentLayoutGuide.bottomAnchor),
            stripRow.leadingAnchor.constraint(equalTo: stripScroll.contentLayoutGuide.leadingAnchor, constant: Self.edgeInset),
            stripRow.trailingAnchor.constraint(equalTo: stripScroll.contentLayoutGuide.trailingAnchor, constant: -Self.edgeInset),
            stripScroll.frameLayoutGuide.heightAnchor.constraint(equalTo: stripRow.heightAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The strip is as short as its pills; their touch bands reach past it.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        ExtensionStripPillHitBand.hitTest(point, in: self, with: event)
    }

    /// Views the strip shows before its entries (chat pills) and after them.
    func setStripAccessories(leading: [UIView], trailing: [UIView]) {
        guard !leading.elementsEqual(leadingViews, by: ===) || !trailing.elementsEqual(trailingViews, by: ===) else {
            return
        }
        leadingViews = leading
        trailingViews = trailing
        lastContent.map(apply)
    }

    /// Whether the panel shows anything for `content`.
    func hasVisibleContent(_ content: Content) -> Bool {
        !leadingViews.isEmpty || !trailingViews.isEmpty || !stripEntries(content).isEmpty
    }

    func apply(_ content: Content) {
        lastContent = content
        let palette = content.themeID.palette
        let entries = stripEntries(content)
        let ids = entries.map(\.id)

        if let lastCollapseRequestID, lastCollapseRequestID != content.collapseRequestID {
            expandedEntryID = nil
            onExpandedEntryChange?(false)
        }
        lastCollapseRequestID = content.collapseRequestID
        if let expandedEntryID, !content.isAskPending, !ids.contains(expandedEntryID) {
            self.expandedEntryID = nil
            onExpandedEntryChange?(false)
        }

        let shownEntryID = content.hidesDrawer ? nil : expandedEntryID
        var arranged: [UIView] = leadingViews
        var keptPills: [String: ExtensionSurfaceStripPill] = [:]
        for entry in entries {
            let pill = pills[entry.id] ?? ExtensionSurfaceStripPill()
            let pane = ExtensionPanelPillRole(
                surfaceId: entry.panelSurfaceId,
                opensPanel: entry.opensPanel,
                shownSurfaceId: content.paneSurfaceId,
                actions: actions
            )
            pill.apply(
                entry,
                isActive: entry.id == shownEntryID || pane.inPane,
                inPane: pane.inPane,
                placement: placement,
                palette: palette
            )
            let id = entry.id
            pill.onTap = pane.tapAction { [weak self] in self?.toggle(id) }
            pill.openInPane = pane.openInPane
            keptPills[entry.id] = pill
            arranged.append(pill)
        }
        arranged.append(contentsOf: trailingViews)
        pills = keptPills
        updateClock()
        if !stripRow.arrangedSubviews.elementsEqual(arranged, by: ===) {
            for view in stripRow.arrangedSubviews where !arranged.contains(where: { $0 === view }) {
                view.removeFromSuperview()
            }
            for (index, view) in arranged.enumerated() {
                stripRow.insertArrangedSubview(view, at: index)
            }
        }
        stripScroll.isHidden = arranged.isEmpty

        let active = shownEntryID.flatMap { id in entries.first { $0.id == id } }
        if let active {
            if drawer?.entryID != active.id {
                drawer?.removeFromSuperview()
                let next = ExtensionSurfaceDrawerView(entry: active, placement: placement, actions: actions)
                next.onCollapse = { [weak self] in self?.setExpanded(nil) }
                drawerSlot.addArrangedSubview(next)
                drawerSlot.isHidden = false
                drawer = next
            }
            drawer?.actions = actions
            drawer?.apply(
                active,
                themeID: content.themeID,
                messageQueue: content.messageQueue,
                sessionLiveTails: content.sessionLiveTails
            )
        } else if let drawer {
            drawer.removeFromSuperview()
            drawerSlot.isHidden = true
            self.drawer = nil
        }
    }

    private func toggle(_ id: String) {
        setExpanded(expandedEntryID == id && lastContent?.hidesDrawer != true ? nil : id)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateClock()
    }

    /// A chat view's count is text: the strip draws its pills again once a second while one
    /// counts and the strip is in the window, and never otherwise.
    private func updateClock() {
        let counts = window != nil && lastContent?.chatViews.contains { $0.since != nil } == true
        guard counts != (clock != nil) else { return }
        clock?.invalidate()
        clock = nil
        guard counts else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let lastContent = self.lastContent else { return }
                self.apply(lastContent)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    private func setExpanded(_ id: String?) {
        let changed = expandedEntryID != id
        expandedEntryID = id
        if changed, let lastContent {
            // A host that sizes this panel from outside (a SwiftUI preview)
            // measures it again.
            invalidateIntrinsicContentSize()
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.10, delay: 0, options: .curveEaseOut) {
                self.apply(lastContent)
                self.superview?.layoutIfNeeded()
            }
        }
        onExpandedEntryChange?(id != nil)
    }

    private func stripEntries(_ content: Content) -> [ExtensionSurfaceStripEntry] {
        let surface = content.surface
        var result: [ExtensionSurfaceStripEntry] = []
        if placement.showsChrome {
            if let title = surface.title?.trimmedNonEmpty {
                result.append(.title(title))
            }
            result.append(contentsOf: surface.standaloneStatusEntries().map {
                .status(id: $0.id, key: $0.key, text: $0.text)
            })
        }
        result.append(contentsOf: surface.widgetEntries(in: placement).map { entry in
            switch entry {
            case .native(let nativeSurface):
                return .native(
                    nativeSurface,
                    statusText: surface.attachedStatusText(
                        for: nativeSurface.key,
                        extensionScopeId: nativeSurface.extensionScopeId
                    )
                )
            case .widget(let widget):
                return .widget(
                    widget,
                    statusText: surface.attachedStatusText(for: widget.key, extensionScopeId: widget.extensionScopeId),
                    titleOverride: surface.displayTitle(for: widget)
                )
            }
        })
        if placement == .aboveEditor {
            result.append(contentsOf: content.chatViews.map {
                .chatView($0, opensInPane: content.chatViewsOpeningPane.contains($0.id))
            })
        }
        if let messageQueue = content.messageQueue, messageQueue.hasVisibleEntry {
            let media = MessageQueueAttachmentPresentation.mediaCounts(in: messageQueue.queue)
            result.append(.messageQueue(
                steeringCount: messageQueue.queue.steering.count,
                followUpCount: messageQueue.queue.followUp.count,
                photoCount: media.photos,
                fileCount: media.files,
                words: messageQueue.words
            ))
        }
        return result
    }
}
