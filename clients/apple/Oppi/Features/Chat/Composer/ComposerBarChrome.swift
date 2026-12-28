import PhotosUI
import UIKit

/// Snapshot of theme colors for UIKit composer chrome. Built from `ThemePalette`
/// on the SwiftUI seam so this file stays SwiftUI-free.
struct ComposerThemeColors {
    var bg: UIColor
    var bgDark: UIColor
    var bgHighlight: UIColor
    var fg: UIColor
    var fgDim: UIColor
    var comment: UIColor
    var blue: UIColor
    var cyan: UIColor
    var green: UIColor
    var orange: UIColor
    var purple: UIColor
    var red: UIColor
    var yellow: UIColor
    var scrim: UIColor
    var elevatedStroke: UIColor
    var floatingFill: UIColor
}

enum ComposerAttachmentButtonPlacement {
    case leading
    case trailing
}

/// The + menu and media pickers shared by the inline and expanded composers.
@MainActor
enum ComposerAttachmentPickers {
    /// Photo Library, Camera, Scan Object (when `offersObjectScan`), Choose
    /// File, in the app's menu order. Item identifiers are
    /// `<identifierPrefix>.<item>`. After them what the chat's server offers, by its own title and symbol.
    static func menu(
        identifierPrefix: String,
        offersObjectScan: Bool,
        offers: [ChatOffer] = [],
        onOffer: @escaping (ChatOffer) -> Void = { _ in },
        onSelect: @escaping (PaperMarkupCanvasSession.AttachmentMenuItem) -> Void
    ) -> UIMenu {
        let items = PaperMarkupCanvasSession.attachmentMenuItems(offersObjectScan: offersObjectScan)
        return UIMenu(children: items.map { item in
            UIAction(
                title: item.title,
                image: UIImage(systemName: item.systemImage),
                identifier: UIAction.Identifier("\(identifierPrefix).\(String(describing: item))")
            ) { _ in onSelect(item) }
        } + offers.map { offer in
            UIAction(
                title: offer.title,
                image: UIImage(systemName: offer.symbol),
                identifier: UIAction.Identifier("\(identifierPrefix).offer.\(offer.id)")
            ) { _ in onOffer(offer) }
        })
    }

    /// Over full screen keeps the composer's presenter in the window.
    static func photoLibrary(delegate: PHPickerViewControllerDelegate) -> PHPickerViewController {
        let picker = PHPickerViewController(
            configuration: PhotoLibraryPicker.makeConfiguration(
                selectionLimit: ComposerShared.maxPhotoSelectionCount
            )
        )
        picker.delegate = delegate
        picker.modalPresentationStyle = .overFullScreen
        return picker
    }

    static func camera(
        delegate: UIImagePickerControllerDelegate & UINavigationControllerDelegate
    ) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = delegate
        picker.modalPresentationStyle = .overFullScreen
        return picker
    }
}

/// Composer capsule: the same untinted Liquid Glass as its pills and the
/// app's floating controls, a theme hairline, and 20pt continuous corners.
/// Glass blurs the timeline behind it, so the bar needs no opaque fill.
final class ComposerThemedPanelView: UIView {
    var cornerRadius: CGFloat = 20 {
        didSet { applyShape() }
    }

    private let glassView = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    let contentView = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        glassView.clipsToBounds = true
        contentView.backgroundColor = .clear
        addSubview(glassView)
        addSubview(contentView)
        for view in [glassView, contentView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        applyShape()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `surface`: an opaque fill in place of the glass, while there is something to read on it.
    func apply(colors: ComposerThemeColors, surface: UIColor? = nil) {
        layer.borderColor = colors.elevatedStroke.cgColor
        layer.borderWidth = 0.5
        glassView.isHidden = surface != nil
        contentView.backgroundColor = surface ?? .clear
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyShape()
    }

    private func applyShape() {
        let radius = cornerRadius
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        clipsToBounds = true
        for view in [glassView, contentView] {
            view.layer.cornerRadius = radius
            view.layer.cornerCurve = .continuous
            view.clipsToBounds = true
        }
    }
}

/// Circle send / stop / ignore control with a 44pt hit target and press fade.
/// The composer's Send and Stop: the symbol and colors its primary button
/// draws for each. The SSH terminal bar draws a coding agent's Return and
/// interrupt keys with the same looks (`SSHTerminalPillButton.showAgentKey`).
struct ComposerPrimaryActionLook {
    let systemImage: String
    let fill: UIColor
    let stroke: UIColor
    let foreground: UIColor
    let symbol: UIImage.SymbolConfiguration

    static let sendSymbol = "arrow.up"
    static let stopSymbol = "stop.fill"

    /// Send while it can send: blue, purple while the agent is busy (the
    /// message steers the running turn).
    static func send(busy: Bool, colors: ComposerThemeColors) -> Self {
        filled(sendSymbol, fill: busy ? colors.purple : colors.blue, colors: colors, pointSize: 15)
    }

    /// Stop while a turn runs: red, orange once stopping.
    static func stop(stopping: Bool, colors: ComposerThemeColors) -> Self {
        filled(stopSymbol, fill: stopping ? colors.orange : colors.red, colors: colors, pointSize: 14)
    }

    private static func filled(_ systemImage: String, fill: UIColor, colors: ComposerThemeColors, pointSize: CGFloat) -> Self {
        Self(
            systemImage: systemImage,
            fill: fill,
            stroke: fill.withAlphaComponent(0.9),
            foreground: ComposerColorContrast.foreground(for: fill, fg: colors.fg, bg: colors.bg),
            symbol: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
        )
    }
}

final class ComposerCircleActionButton: UIButton {
    var visualDiameter: CGFloat = ComposerInputMetrics.controlDiameter {
        didSet { invalidateIntrinsicContentSize() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configurationUpdateHandler = { button in
            button.alpha = button.isEnabled ? (button.isHighlighted ? 0.82 : 1) : 0.45
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// A word in place of the symbol makes it a capsule as wide as the word needs.
    override var intrinsicContentSize: CGSize {
        let width = configuration?.title == nil ? visualDiameter : max(super.intrinsicContentSize.width, visualDiameter)
        return CGSize(width: width, height: visualDiameter)
    }

    func apply(title: String, colors: ComposerThemeColors) {
        visualDiameter = ComposerInputMetrics.controlDiameter
        configuration = AskStyle.button(.main, title: title, colors)
        invalidateIntrinsicContentSize()
    }

    func apply(
        systemImage: String,
        fill: UIColor,
        stroke: UIColor,
        foreground: UIColor,
        showsProgress: Bool,
        diameter: CGFloat = ComposerInputMetrics.controlDiameter,
        symbol: UIImage.SymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)
    ) {
        visualDiameter = diameter
        var config = UIButton.Configuration.plain()
        config.background.backgroundColor = fill
        config.background.strokeColor = stroke
        config.background.strokeWidth = 1
        config.background.cornerRadius = diameter / 2
        config.cornerStyle = .capsule
        config.baseForegroundColor = foreground
        config.contentInsets = .zero
        if showsProgress {
            config.image = nil
            config.showsActivityIndicator = true
        } else {
            config.showsActivityIndicator = false
            config.image = UIImage(systemName: systemImage)
            config.preferredSymbolConfigurationForImage = symbol
        }
        configuration = config
        invalidateIntrinsicContentSize()
    }

    func apply(
        _ look: ComposerPrimaryActionLook,
        showsProgress: Bool,
        diameter: CGFloat = ComposerInputMetrics.controlDiameter
    ) {
        apply(
            systemImage: look.systemImage, fill: look.fill, stroke: look.stroke, foreground: look.foreground,
            showsProgress: showsProgress, diameter: diameter, symbol: look.symbol
        )
    }
}

/// The composer's action pills are shorter than a comfortable touch. Each pill,
/// and each container that holds pills, accepts touches across a 44pt band
/// around its bounds; the action row's own bounds still clip that band.
enum ComposerHitTarget {
    static let minimumSide: CGFloat = 44

    static func contains(_ point: CGPoint, in bounds: CGRect, minimumSide: CGFloat = Self.minimumSide) -> Bool {
        bounds.insetBy(
            dx: min(0, (bounds.width - minimumSide) / 2),
            dy: min(0, (bounds.height - minimumSide) / 2)
        ).contains(point)
    }
}

/// Holds action pills without clipping their hit band to the pills' height.
final class ComposerPillStackView: UIStackView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        ComposerHitTarget.contains(point, in: bounds)
    }
}

/// The composer's action row. It refits its pop-up controls
/// (`ComposerBarController.fitPopUpActions`) each time it lays out, when its
/// own width is current: the bar's `viewDidLayoutSubviews` can run before a
/// narrowed row (a pane split) gets its new bounds.
final class ComposerActionRowStackView: UIStackView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

/// Scrolling row of action pills; see `ComposerPillStackView`.
final class ComposerPillScrollView: UIScrollView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        ComposerHitTarget.contains(point, in: bounds)
    }
}

/// Glass capsule used for attach and busy-mode. Matches the SwiftUI
/// `.glassEffect(.regular, in: Capsule())` pills: clear glass under plain
/// content, so the label keeps the theme foreground instead of the dark
/// glyphs a glass button configuration picks over the composer.
final class ComposerGlassPillButton: UIButton {
    private let glassView = UIVisualEffectView(effect: UIGlassEffect(style: .regular))

    override init(frame: CGRect) {
        super.init(frame: frame)
        glassView.isUserInteractionEnabled = false
        glassView.clipsToBounds = true
        insertSubview(glassView, at: 0)
        configurationUpdateHandler = { button in
            button.alpha = button.isEnabled ? (button.isHighlighted ? 0.82 : 1) : 0.45
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        glassView.frame = bounds
        glassView.layer.cornerRadius = bounds.height / 2
        glassView.layer.cornerCurve = .continuous
        sendSubviewToBack(glassView)
    }

    /// True once `applyPopUpStyle` ran: the gray capsule of the row's pop-up
    /// buttons (a circle when it has no title), with no glass of its own.
    /// `apply` puts the glass pill back.
    private var usesPopUpStyle = false {
        didSet {
            guard usesPopUpStyle != oldValue else { return }
            glassView.isHidden = usesPopUpStyle
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: CGSize {
        if usesPopUpStyle {
            let width = configuration?.title == nil ? ComposerPopUpButton.height : super.intrinsicContentSize.width
            return CGSize(width: max(width, ComposerPopUpButton.height), height: ComposerPopUpButton.height)
        }
        if configuration?.title == nil, configuration?.image != nil {
            return CGSize(width: 36, height: 23)
        }
        return super.intrinsicContentSize
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        ComposerHitTarget.contains(point, in: bounds)
    }

    /// The "+" (a symbol) or the busy send mode (a title with the pop-up
    /// indicator) in a row of pop-up buttons (`ComposerAction.Chrome.popUp`):
    /// the same gray capsule, height, and body text, so the row reads as one set.
    func applyPopUpStyle(colors: ComposerThemeColors, systemImage: String? = nil, title: String? = nil) {
        usesPopUpStyle = true
        var config = ComposerPopUpButton.baseConfiguration(
            tint: colors.fg,
            fill: ComposerPopUpButton.fill(for: colors)
        )
        if let systemImage {
            config.image = UIImage(systemName: systemImage, withConfiguration: UIImage.SymbolConfiguration(textStyle: .body))
        }
        if let title {
            config.title = title
            config.indicator = .popup
            config.indicatorColorTransformer = UIConfigurationColorTransformer { _ in .secondaryLabel }
            config.titleLineBreakMode = .byTruncatingTail
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = UIFont.preferredFont(forTextStyle: .body)
                return outgoing
            }
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        } else {
            config.contentInsets = .zero
        }
        configuration = config
        isPointerInteractionEnabled = true
        invalidateIntrinsicContentSize()
    }

    func apply(
        title: String?,
        systemImage: String?,
        colors: ComposerThemeColors,
        chevron: Bool = false,
        symbolPointSize: CGFloat = 13,
        weight: UIImage.SymbolWeight = .semibold
    ) {
        usesPopUpStyle = false
        isPointerInteractionEnabled = false
        var config = UIButton.Configuration.plain()
        config.background.backgroundColor = .clear
        config.baseForegroundColor = colors.fg
        let horizontal: CGFloat = title == nil ? 12 : 11
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: horizontal, bottom: 6, trailing: horizontal)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .caption1).withWeight(.semibold)
            return outgoing
        }
        if let title {
            config.title = title
        }
        if let systemImage {
            config.image = UIImage(
                systemName: systemImage,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: weight)
            )
            if title != nil {
                config.imagePadding = 5
            }
        }
        if chevron {
            config.imagePlacement = .trailing
            config.image = UIImage(
                systemName: "chevron.up.chevron.down",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: UIFont.preferredFont(forTextStyle: .caption2).pointSize,
                    weight: .semibold
                )
            )
            config.imagePadding = 5
        }
        configuration = config
        invalidateIntrinsicContentSize()
    }
}

/// Model / thinking / agent / workspace pill. Matches the SwiftUI `PillLabel`
/// (caption2, 11pt icon, trailing chevron, 21pt capsule) with a 44pt hit band.
///
/// In the compact action row the row can run out of room. A pill that may
/// collapse gives up its title for its icon alone (a round button with the
/// whole icon), then a pill that may truncate keeps at least about eight
/// letters and cuts its title at the tail with an ellipsis, as the chat's own
/// field draws it (`ComposerPopUpFit`).
final class ComposerToolbarPillButton: UIButton {
    typealias Display = ComposerPillDisplay
    private static let horizontalPadding: CGFloat = 10
    private static let collapsedPadding: CGFloat = 3
    private static let verticalPadding: CGFloat = 2
    private static let minimumContentHeight: CGFloat = 17
    private static let iconSide: CGFloat = 11
    private static let collapsedIconSide: CGFloat = 15
    private static let chevronWidth: CGFloat = 9
    private static let chevronHeight: CGFloat = 11
    private static let minimumTitleLetters = 8

    private let glassView = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let stack = UIStackView()
    private let iconView = UIImageView()
    private let captionLabel = UILabel()
    private let chevronView = UIImageView()
    private var iconWidthConstraint: NSLayoutConstraint?
    private var iconHeightConstraint: NSLayoutConstraint?
    private var stackLeading: NSLayoutConstraint?
    private var stackTrailing: NSLayoutConstraint?
    private var title = ""
    private var showsChevron = false
    private var collapsible = false
    private var allowsTruncation = true
    private(set) var display = Display.full
    private var truncatedWidth: CGFloat?
    private var measuredFit: ComposerPopUpFit.Item?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits.insert(.button)
        glassView.clipsToBounds = true
        glassView.isUserInteractionEnabled = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 3
        stack.isUserInteractionEnabled = false
        iconView.contentMode = .scaleAspectFit
        captionLabel.font = UIFont.monospacedDigitSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .caption2).pointSize,
            weight: .medium
        )
        captionLabel.lineBreakMode = .byTruncatingTail
        captionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        captionLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let chevronConfig = UIImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevronView.image = UIImage(systemName: "chevron.down", withConfiguration: chevronConfig)
        chevronView.contentMode = .scaleAspectFit
        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(captionLabel)
        stack.addArrangedSubview(chevronView)
        addSubview(glassView)
        addSubview(stack)
        glassView.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        let iconW = iconView.widthAnchor.constraint(equalToConstant: Self.iconSide)
        let iconH = iconView.heightAnchor.constraint(equalToConstant: Self.iconSide)
        iconWidthConstraint = iconW
        iconHeightConstraint = iconH
        let leading = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.horizontalPadding)
        let trailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.horizontalPadding)
        stackLeading = leading
        stackTrailing = trailing
        NSLayoutConstraint.activate([
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor),
            leading,
            trailing,
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalPadding),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.verticalPadding),
            iconW,
            iconH,
            chevronView.widthAnchor.constraint(equalToConstant: Self.chevronWidth),
            chevronView.heightAnchor.constraint(equalToConstant: Self.chevronHeight),
            stack.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumContentHeight),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Sized by the label, not UIButton's empty-content default (about
    /// 30×34), which squeezed the title away and made the pill tall.
    override var intrinsicContentSize: CGSize {
        let height = pillHeight
        switch display {
        case .full:
            return CGSize(width: width(for: .full), height: height)
        case .iconOnly:
            return CGSize(width: height, height: height)
        case .truncated:
            return CGSize(width: truncatedWidth ?? width(for: .full), height: height)
        }
    }

    private var pillHeight: CGFloat {
        let captionHeight = captionLabel.isHidden ? 0 : ceil(captionLabel.font.lineHeight)
        let iconHeight = iconView.image == nil ? 0 : iconSide(for: display)
        let chevronHeight = display == .iconOnly || !showsChevron ? 0 : Self.chevronHeight
        let content = max(max(captionHeight, iconHeight), chevronHeight)
        return max(ceil(content), Self.minimumContentHeight) + Self.verticalPadding * 2
    }

    /// What `ComposerPopUpFit` needs: the widths of each display. Measured
    /// once per content, not on every layout pass that asks.
    var fitItem: ComposerPopUpFit.Item {
        if let measuredFit { return measuredFit }
        let full = width(for: .full)
        let minimum: CGFloat
        if allowsTruncation, title.count > Self.minimumTitleLetters {
            // Keep about eight letters of this name, whatever its script.
            let kept = titleWidth(String(title.prefix(Self.minimumTitleLetters)))
            minimum = min(full, width(for: .full, titleWidth: kept))
        } else {
            minimum = full
        }
        let item = ComposerPopUpFit.Item(
            full: full,
            iconOnly: collapsible && iconView.image != nil ? roundDiameter : nil,
            minimum: minimum
        )
        measuredFit = item
        return item
    }

    /// Sets how the row's fit pass wants this pill drawn. The button's own
    /// intrinsic width carries the fitted display, so the row's controls keep
    /// the widths it resolved instead of squeezing a stack inside a button.
    func setDisplay(_ result: ComposerPopUpFit.Result) {
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        let nextWidth = result.display == .truncated ? result.width : nil
        guard display != result.display || truncatedWidth != nextWidth else { return }
        display = result.display
        truncatedWidth = nextWidth
        applyDisplay()
        invalidateIntrinsicContentSize()
    }

    private var roundDiameter: CGFloat {
        max(Self.collapsedIconSide, Self.minimumContentHeight) + Self.verticalPadding * 2
    }

    private func iconSide(for display: Display) -> CGFloat {
        guard iconView.image != nil else { return 0 }
        return display == .iconOnly || title.isEmpty ? Self.collapsedIconSide : Self.iconSide
    }

    private func horizontalPadding(for display: Display) -> CGFloat {
        display == .iconOnly ? Self.collapsedPadding : Self.horizontalPadding
    }

    private func titleWidth(_ text: String) -> CGFloat {
        let font = captionLabel.font ?? UIFont.preferredFont(forTextStyle: .caption2)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    private func width(for display: Display, titleWidth override: CGFloat? = nil) -> CGFloat {
        let side = iconSide(for: display)
        var widths: [CGFloat] = []
        if side > 0 { widths.append(side) }
        if display != .iconOnly, !title.isEmpty {
            widths.append(override ?? titleWidth(title))
        }
        if display != .iconOnly, showsChevron {
            widths.append(Self.chevronWidth)
        }
        let content = widths.reduce(0, +) + stack.spacing * CGFloat(max(widths.count - 1, 0))
        return ceil(content) + horizontalPadding(for: display) * 2
    }

    private func applyDisplay() {
        let iconOnly = display == .iconOnly
        captionLabel.isHidden = iconOnly || title.isEmpty
        chevronView.isHidden = iconOnly || !showsChevron
        iconView.isHidden = iconView.image == nil
        let side = iconSide(for: display)
        iconWidthConstraint?.constant = side
        iconHeightConstraint?.constant = side
        let padding = horizontalPadding(for: display)
        stackLeading?.constant = padding
        stackTrailing?.constant = -padding
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glassView.layer.cornerRadius = bounds.height / 2
        glassView.layer.cornerCurve = .continuous
    }

    override var isHighlighted: Bool {
        didSet { alpha = isEnabled ? (isHighlighted ? 0.82 : 1) : 0.45 }
    }

    override var isEnabled: Bool {
        didSet { alpha = isEnabled ? (isHighlighted ? 0.82 : 1) : 0.45 }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        ComposerHitTarget.contains(point, in: bounds)
    }

    func apply(
        title: String,
        icon: UIImage?,
        tint: UIColor,
        showsChevron: Bool,
        colors: ComposerThemeColors,
        collapsible: Bool = false,
        keepsFullTitle: Bool = false
    ) {
        self.title = title
        self.showsChevron = showsChevron
        self.collapsible = collapsible && icon != nil
        allowsTruncation = !keepsFullTitle
        measuredFit = nil
        captionLabel.text = title
        captionLabel.textColor = tint
        chevronView.tintColor = tint
        iconView.image = icon
        iconView.tintColor = tint
        glassView.backgroundColor = colors.floatingFill.withAlphaComponent(0.001)
        applyDisplay()
        invalidateIntrinsicContentSize()
    }
}

/// Review-comment template chip.
final class ComposerActionChipButton: UIButton {
    override init(frame: CGRect) {
        super.init(frame: frame)
        configurationUpdateHandler = { button in
            button.alpha = button.isEnabled ? (button.isHighlighted ? 0.82 : 1) : 0.45
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(title: String, systemImage: String?, colors: ComposerThemeColors) {
        var config = UIButton.Configuration.plain()
        config.cornerStyle = .capsule
        config.baseForegroundColor = colors.fg
        config.background.backgroundColor = colors.bgHighlight.withAlphaComponent(0.85)
        config.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12)
        config.title = title
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
            return outgoing
        }
        if let systemImage {
            config.image = UIImage(
                systemName: systemImage,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            )
            config.imagePadding = 6
        }
        configuration = config
    }
}

/// Trailing review-comment cancel control.
final class ComposerActionCancelButton: UIButton {
    override init(frame: CGRect) {
        super.init(frame: frame)
        configurationUpdateHandler = { button in
            button.alpha = button.isEnabled ? (button.isHighlighted ? 0.82 : 1) : 0.45
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(colors: ComposerThemeColors) {
        var config = UIButton.Configuration.plain()
        config.baseForegroundColor = colors.fgDim
        config.background.backgroundColor = colors.bgHighlight.withAlphaComponent(0.85)
        config.background.cornerRadius = 16
        config.contentInsets = .zero
        config.image = UIImage(
            systemName: "xmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        )
        configuration = config
        accessibilityLabel = "Cancel comment"
    }

    override var intrinsicContentSize: CGSize { CGSize(width: 32, height: 32) }
}

enum ComposerColorContrast {
    static func contrastingForeground(on fill: UIColor, candidates: [UIColor]) -> UIColor {
        let fillLum = relativeLuminance(of: fill)
        return candidates.max { lhs, rhs in
            contrastRatio(relativeLuminance(of: lhs), fillLum)
                < contrastRatio(relativeLuminance(of: rhs), fillLum)
        } ?? candidates[0]
    }

    /// The first of `candidates` that reads as text on `fill` (WCAG AA), else
    /// the one that reads best.
    static func readable(on fill: UIColor, candidates: [UIColor]) -> UIColor {
        let fillLum = relativeLuminance(of: fill)
        return candidates.first {
            contrastRatio(relativeLuminance(of: $0), fillLum) >= ThemeContrast.Level.text
        } ?? contrastingForeground(on: fill, candidates: candidates)
    }

    static func foreground(for fill: UIColor, fg: UIColor, bg: UIColor) -> UIColor {
        contrastingForeground(on: fill, candidates: [fg, bg])
    }

    private static func contrastRatio(_ first: CGFloat, _ second: CGFloat) -> CGFloat {
        let lighter = max(first, second)
        let darker = min(first, second)
        return (lighter + 0.05) / (darker + 0.05)
    }

    private static func relativeLuminance(of color: UIColor) -> CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return 0 }
        func linear(_ c: CGFloat) -> CGFloat {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
}

extension UIFont {
    fileprivate func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight],
        ])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}

final class ComposerFilePillStripView: UIView {
    var onRemove: ((String) -> Void)?

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var colors = ComposerThemeColors.placeholder

    override init(frame: CGRect) {
        super.init(frame: frame)
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(pointers: [PendingFileReference], colors: ComposerThemeColors) {
        self.colors = colors
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for file in pointers {
            let pill = ComposerRepoFilePillView()
            pill.apply(file: file, colors: colors, onRemove: { [weak self] in
                self?.onRemove?(file.id)
            })
            stack.addArrangedSubview(pill)
        }
        isHidden = pointers.isEmpty
    }
}

final class ComposerRepoFilePillView: UIView {
    private var thing: ThingCard?
    private lazy var iconSide = [iconView.widthAnchor.constraint(equalToConstant: 12), iconView.heightAnchor.constraint(equalToConstant: 12)]
    private let prefixLabel = UILabel()
    private let iconView = UIImageView()
    private let nameLabel = UILabel()
    private let removeButton = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        prefixLabel.font = UIFont.preferredFont(forTextStyle: .caption2).withWeight(.semibold)
        nameLabel.font = UIFont.monospacedSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .caption2).pointSize,
            weight: .regular
        )
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        iconView.contentMode = .scaleAspectFit
        let xConfig = UIImage.SymbolConfiguration(pointSize: 9, weight: .bold)
        removeButton.setImage(UIImage(systemName: "xmark", withConfiguration: xConfig), for: .normal)
        removeButton.accessibilityLabel = "Remove file"

        let stack = UIStackView(arrangedSubviews: [prefixLabel, iconView, nameLabel, removeButton])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            removeButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
            removeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 22),
        ] + iconSide)
        layer.cornerRadius = 11
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(file: PendingFileReference, colors: ComposerThemeColors, onRemove: @escaping () -> Void) {
        let accent: UIColor
        switch file.kind {
        case .reviewFile: accent = colors.cyan
        case .workspaceFile: accent = colors.purple
        case .gitCommit: accent = colors.orange
        case .thing: accent = colors.blue
        }
        prefixLabel.text = file.displayPrefix ?? {
            switch file.kind {
            case .reviewFile: return "Review"
            case .workspaceFile: return "Repo"
            case .gitCommit: return "Commit"
            case .thing: return ServerPlaceWords.thing
            }
        }()
        prefixLabel.textColor = accent
        nameLabel.text = file.displayName
        nameLabel.textColor = colors.fg
        let icon: FileIcon
        switch file.kind {
        case .gitCommit:
            icon = FileIcon(symbolName: "arrow.triangle.branch", tint: .orange)
        case .thing:
            icon = FileIcon.forPath("")
        case .workspaceFile, .reviewFile:
            icon = file.isDirectory
                ? FileIcon(symbolName: "folder.fill", tint: .yellow)
                : FileIcon.forPath(file.path)
        }
        iconView.image = icon.uiImage(pointSize: 9, weight: .medium)
        removeButton.tintColor = colors.comment
        removeButton.removeTarget(nil, action: nil, for: .allEvents)
        removeButton.addAction(UIAction { _ in onRemove() }, for: .touchUpInside)
        backgroundColor = accent.withAlphaComponent(0.10)
        layer.borderColor = accent.withAlphaComponent(0.18).cgColor
        if let thing = file.thing { show(thing, accent: accent) }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { thing?.askHome(from: self) }
    }

    /// A thing is its symbol and its name, which isn't a path; behind the lock where it lives, neither.
    private func show(_ thing: ThingCard, accent: UIColor) {
        self.thing = thing
        let isHidden = thing.isBehindLock()
        prefixLabel.isHidden = true
        nameLabel.font = UIFont.preferredFont(forTextStyle: .caption1)
        nameLabel.text = isHidden ? ServerPlaceWords.thing : thing.title
        nameLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        iconView.image = thing.image(isBehindLock: isHidden)
        // A name's symbol, not a file's small icon.
        iconSide.forEach { $0.constant = 16 }
        iconView.tintColor = accent
        accessibilityIdentifier = "chat.thing.chip"
        nameLabel.accessibilityIdentifier = "chat.thing.chip.name"
        removeButton.accessibilityLabel = String(localized: "Remove \(nameLabel.text ?? "")")
        removeButton.accessibilityIdentifier = "chat.thing.chip.remove"
    }
}

/// The composer's dictation notice slot: shows either the "Dictation stopped"
/// failure notice (Retry + Dismiss, with touch-hold on the auto-dismiss timer),
/// the same card for a dictation server that needs a look (its page + Dismiss),
/// or the compact final-pass notice ("Final pass changed N word(s) · Show · Undo").
final class ComposerDictationFailureView: UIView {
    var onRetry: (() -> Void)?
    var onOpenServer: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onInteractionChange: ((Bool) -> Void)?
    var onShowFinalPass: ((UIView) -> Void)?
    var onUndoFinalPass: (() -> Void)?

    /// Horizontal outer inset applied in final-pass mode so the inline notice aligns
    /// with the composer capsule (22pt in ChatComposerOwner; 0pt in ExpandedComposerView
    /// where the wrapper already provides horizontal margins).
    var finalPassHorizontalInset: CGFloat = 22 {
        didSet {
            finalPassLeadingConstraint?.constant = finalPassHorizontalInset
            finalPassTrailingConstraint?.constant = -finalPassHorizontalInset
        }
    }

    private let failureStack = UIStackView()
    private let titleLabel = UILabel()
    private let messageLabel = UILabel()
    /// Retry, or the way to the dictation server's page, by the notice's kind.
    private let retryButton = UIButton(type: .system)
    private var kind = VoiceCaptureFailure.Kind.stopped
    private lazy var dismissButton = NoticeChrome.dismissButton(identifier: "composer.dictationFailure.dismiss") { [weak self] in
        self?.onDismiss?()
    }
    private let finalPassNotice = DictationFinalPassNoticeRowView(
        identifierPrefix: "composer.dictation.finalPass",
        adaptsForAccessibilityWidth: false
    )
    var finalPassShowButton: UIButton { finalPassNotice.showButton }
    var finalPassUndoButton: UIButton { finalPassNotice.undoButton }
    private var finalPassLeadingConstraint: NSLayoutConstraint?
    private var finalPassTrailingConstraint: NSLayoutConstraint?
    private var failureConstraints: [NSLayoutConstraint] = []
    private var finalPassConstraints: [NSLayoutConstraint] = []
    private var isShowingFinalPass = false

    private var touchHold: NoticeTouchHold?
    private var messageView: NoticeMessageView?
    /// Centers the X on the title's first line; follows the title's font.
    private var dismissCenterOffset: NSLayoutConstraint?

    /// Wires Retry, Dismiss, touch-hold, and final-pass Show/Undo to whichever
    /// manager the host has now.
    func connect(
        manager: @escaping () -> VoiceInputManager?,
        retry: @escaping () -> Void,
        showFinalPass: ((UIView) -> Void)? = nil,
        undoFinalPass: (() -> Void)? = nil
    ) {
        onRetry = retry
        onOpenServer = { [weak self] in
            guard let screen = self?.nearestViewController else { return }
            manager()?.dismissCaptureFailure()
            DictationServerViewController.present(from: screen)
        }
        onDismiss = { manager()?.dismissCaptureFailure() }
        onInteractionChange = { manager()?.setCaptureFailureInteracting($0) }
        onShowFinalPass = showFinalPass
        onUndoFinalPass = undoFinalPass
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "composer.dictationFailure"
        titleLabel.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        titleLabel.numberOfLines = 0
        titleLabel.lineBreakMode = .byWordWrapping
        messageLabel.font = UIFont.preferredFont(forTextStyle: .subheadline)
        messageLabel.numberOfLines = 0
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.accessibilityIdentifier = "composer.dictationFailure.message"
        var retryConfig = UIButton.Configuration.plain()
        retryConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
            return outgoing
        }
        retryConfig.contentInsets = .zero
        retryButton.configuration = retryConfig
        retryButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            switch kind {
            case .stopped: onRetry?()
            case .dictationServer: onOpenServer?()
            }
        }, for: .touchUpInside)
        apply(kind)

        // The X is centered on the title's first line, not the header's middle:
        // the title can wrap at large text sizes.
        let header = UIView()
        for view in [titleLabel, dismissButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        let dismissCenter = dismissButton.centerYAnchor.constraint(equalTo: titleLabel.topAnchor)
        dismissCenterOffset = dismissCenter
        // The header is as short as the title and the X allow.
        let shortest = header.heightAnchor.constraint(equalToConstant: 0)
        shortest.priority = .defaultLow
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: header.topAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: dismissButton.leadingAnchor, constant: -8),
            titleLabel.bottomAnchor.constraint(lessThanOrEqualTo: header.bottomAnchor),
            dismissButton.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            dismissButton.bottomAnchor.constraint(lessThanOrEqualTo: header.bottomAnchor),
            dismissCenter,
            shortest,
        ])
        let message = NoticeChrome.cappedMessage(messageLabel)
        messageView = message
        failureStack.axis = .vertical
        failureStack.alignment = .leading
        failureStack.spacing = 6
        failureStack.translatesAutoresizingMaskIntoConstraints = false
        for arranged in [header, message, retryButton] {
            failureStack.addArrangedSubview(arranged)
        }
        addSubview(failureStack)

        failureConstraints = [
            failureStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            failureStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            failureStack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            failureStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            header.trailingAnchor.constraint(equalTo: failureStack.trailingAnchor),
            message.widthAnchor.constraint(equalTo: failureStack.widthAnchor),
            retryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ]

        // Final-pass inline notice row: "Final pass changed N word(s)  Show  Undo"
        finalPassNotice.onShow = { [weak self] source in self?.onShowFinalPass?(source) }
        finalPassNotice.onUndo = { [weak self] in self?.onUndoFinalPass?() }
        finalPassNotice.isHidden = true
        addSubview(finalPassNotice)

        let leading = finalPassNotice.leadingAnchor.constraint(equalTo: leadingAnchor, constant: finalPassHorizontalInset)
        let trailing = finalPassNotice.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -finalPassHorizontalInset)
        finalPassLeadingConstraint = leading
        finalPassTrailingConstraint = trailing
        finalPassConstraints = [
            leading,
            trailing,
            finalPassNotice.topAnchor.constraint(equalTo: topAnchor),
            finalPassNotice.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]

        NSLayoutConstraint.activate(failureConstraints)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous

        touchHold = NoticeTouchHold(view: self) { [weak self] in self?.onInteractionChange?($0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let firstLineCenter = titleLabel.font.lineHeight / 2
        if dismissCenterOffset?.constant != firstLineCenter { dismissCenterOffset?.constant = firstLineCenter }
        let width = max(bounds.width - 24, 280)
        titleLabel.preferredMaxLayoutWidth = width
        messageLabel.preferredMaxLayoutWidth = width
    }

    private func setMode(finalPass: Bool) {
        guard isShowingFinalPass != finalPass else { return }
        isShowingFinalPass = finalPass
        if finalPass {
            NSLayoutConstraint.deactivate(failureConstraints)
            failureStack.isHidden = true
            finalPassNotice.isHidden = false
            NSLayoutConstraint.activate(finalPassConstraints)
            accessibilityIdentifier = "composer.dictation.finalPass"
        } else {
            NSLayoutConstraint.deactivate(finalPassConstraints)
            finalPassNotice.isHidden = true
            failureStack.isHidden = false
            NSLayoutConstraint.activate(failureConstraints)
            accessibilityIdentifier = "composer.dictationFailure"
        }
    }

    private func apply(_ kind: VoiceCaptureFailure.Kind) {
        self.kind = kind
        let action: String
        switch kind {
        case .stopped:
            titleLabel.text = "Dictation stopped"
            action = "Retry dictation"
            retryButton.accessibilityIdentifier = "composer.dictationFailure.retry"
        case .dictationServer:
            titleLabel.text = String(localized: "Dictation server")
            action = String(localized: "Open Dictation Server")
            retryButton.accessibilityIdentifier = "composer.dictationFailure.openServer"
        }
        retryButton.configuration?.title = action
        retryButton.accessibilityLabel = action
    }

    func apply(_ failure: VoiceCaptureFailure, colors: ComposerThemeColors) {
        setMode(finalPass: false)
        if isHidden || messageLabel.text != failure.message { messageView?.flashWhenOverflowing() }
        messageLabel.text = failure.message
        apply(failure.kind)
        titleLabel.textColor = colors.fg
        messageLabel.textColor = colors.fg
        retryButton.configuration?.baseForegroundColor = colors.fg
        dismissButton.tintColor = colors.comment
        backgroundColor = colors.bgDark
        titleLabel.preferredMaxLayoutWidth = 320
        messageLabel.preferredMaxLayoutWidth = 320
        isHidden = false
        invalidateIntrinsicContentSize()
    }

    func applyFinalPassNotice(summary: String, colors: ComposerThemeColors) {
        setMode(finalPass: true)
        finalPassNotice.apply(summary: summary, colors: colors)
        backgroundColor = .clear
        isHidden = false
        invalidateIntrinsicContentSize()
    }
}

final class ComposerSendProgressView: UIView {
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let checkView = UIImageView()
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        spinner.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
        checkView.contentMode = .scaleAspectFit
        label.font = UIFont.monospacedSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize,
            weight: .regular
        )
        label.lineBreakMode = .byTruncatingTail
        label.accessibilityIdentifier = "chat.sendProgress"
        let stack = UIStackView(arrangedSubviews: [spinner, checkView, label])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            checkView.widthAnchor.constraint(equalToConstant: 12),
            checkView.heightAnchor.constraint(equalToConstant: 12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// While a send uploads its attachments the line is words alone: each
    /// attachment shows its own progress, so the line adds no second indicator.
    /// `isPaused` shows a pause glyph.
    func apply(
        text: String?,
        isSending: Bool,
        colors: ComposerThemeColors,
        isUploading: Bool = false,
        isPaused: Bool = false
    ) {
        guard let text else {
            setHiddenIfChanged(true)
            spinner.stopAnimating()
            return
        }
        setHiddenIfChanged(false)
        label.text = text
        label.textColor = colors.comment
        spinner.color = colors.comment
        let config = UIImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        if isPaused {
            spinner.stopAnimating()
            spinner.setHiddenIfChanged(true)
            checkView.setHiddenIfChanged(false)
            checkView.image = UIImage(systemName: "pause.circle", withConfiguration: config)
            checkView.tintColor = colors.comment
        } else if isUploading {
            spinner.stopAnimating()
            spinner.setHiddenIfChanged(true)
            checkView.setHiddenIfChanged(true)
        } else if isSending {
            spinner.startAnimating()
            checkView.setHiddenIfChanged(true)
            spinner.setHiddenIfChanged(false)
        } else {
            spinner.stopAnimating()
            spinner.setHiddenIfChanged(true)
            checkView.setHiddenIfChanged(false)
            checkView.image = UIImage(systemName: "checkmark.circle", withConfiguration: config)
            checkView.tintColor = colors.comment
        }
    }
}

extension UIView {
    /// Flips an arranged subview's hidden flag at once, never as a stack-view
    /// animation. An animated hide finishes later and can land after a newer
    /// flip: repeated hides during a rotation left the row hidden when focus
    /// showed it, and commenting with dictation (focus, comment mode, and
    /// dictation start back to back) left the action row and its items laid out
    /// as hidden while visible. Callers animate the resulting layout instead.
    func setHiddenIfChanged(_ hidden: Bool) {
        guard isHidden != hidden else { return }
        Self.performWithoutAnimation { isHidden = hidden }
    }
}

extension ComposerThemeColors {
    /// Used only before the first theme apply; never shown as a designed look.
    static var placeholder: ComposerThemeColors {
        let gray = UIColor.gray
        return ComposerThemeColors(
            bg: gray,
            bgDark: gray,
            bgHighlight: gray,
            fg: .label,
            fgDim: .secondaryLabel,
            comment: .tertiaryLabel,
            blue: .systemBlue,
            cyan: .systemCyan,
            green: .systemGreen,
            orange: .systemOrange,
            purple: .systemPurple,
            red: .systemRed,
            yellow: .systemYellow,
            scrim: gray,
            elevatedStroke: gray,
            floatingFill: gray
        )
    }
}
