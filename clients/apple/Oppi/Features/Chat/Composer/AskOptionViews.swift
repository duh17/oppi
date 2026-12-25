import UIKit

/// How a question's answers are given.
enum AskAnswerStyle: Equatable {
    /// One tap sends the answer: accent words with Send's arrow after them.
    case tap
    /// A tap marks it, with a circle for one pick and a box for several; Send sends.
    case pick

    /// A lone question with one plain pick is answered by a tap. Files are looked at first,
    /// several picks or questions go together, and typed words are never sent without being asked.
    static func of(_ question: AskQuestion, in request: AskRequest, answer: AskAnswer?) -> Self {
        request.questions.count == 1
            && !question.multiSelect
            && !question.options.contains { $0.file != nil }
            && answer?.words == nil ? .tap : .pick
    }
}

/// Where a question's answers stand.
enum AskOptionDensity {
    /// Inside the composer's card.
    case inline
    /// On a page of their own.
    case expanded

    /// One line of text and its insets; a 44 pt touch target either way.
    fileprivate var minimumHeight: CGFloat {
        switch self {
        case .inline: 44
        case .expanded: 48
        }
    }
}

/// What a row or tile shows beside its option.
struct AskOptionState {
    var isPicked = false
    var isMultiSelect = false
    var style = AskAnswerStyle.pick
    var colors: ComposerThemeColors
    var access: MarkdownResourceAccess = .empty
    /// What the answer is filled with; nil on a card, which shows through.
    var surface: UIColor?
}

/// An option as a control: a tap chooses it, a tap on its file or on "View details" opens it large.
/// A finger that slides off cancels, as on a native list row: one choice may send on tap.
class AskOptionControl: UIControl {
    var onTap: (() -> Void)?
    /// The option's file or details page was asked for.
    var onOpen: (() -> Void)?

    fileprivate let imageView = ArtifactPreviewView()
    fileprivate let imageButton = UIButton(type: .custom)
    fileprivate var shown: AskOptionState?
    fileprivate var option: AskOption?
    private var releasedOutside = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        opens(imageButton)
        addAction(UIAction { [weak self] _ in
            guard let self, !self.releasedOutside else { return }
            self.onTap?()
        }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    fileprivate func opens(_ button: UIButton) {
        button.isAccessibilityElement = false
        button.addAction(UIAction { [weak self] _ in self?.open() }, for: .touchUpInside)
    }

    /// A picture whose read failed is read again first; anything else opens.
    private func open() {
        if imageView.trouble?.canRetry == true {
            imageView.retry()
        } else {
            onOpen?()
        }
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let keepsTracking = super.continueTracking(touch, with: event)
        let inside = bounds.contains(touch.location(in: self))
        if isHighlighted != inside { isHighlighted = inside }
        return keepsTracking
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        releasedOutside = touches.first.map { !bounds.contains($0.location(in: self)) } ?? false
        super.touchesEnded(touches, with: event)
        releasedOutside = false
    }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(
                withDuration: isHighlighted ? 0.08 : 0.18, delay: 0,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) { self.applyFill() }
        }
    }

    /// An answer on its way: the others step back, the picked one stays.
    override var isEnabled: Bool {
        didSet {
            alpha = isEnabled || shown?.isPicked == true ? 1 : 0.5
            imageButton.isEnabled = isEnabled
        }
    }

    fileprivate func applyFill() {
        guard let state = shown else { return }
        backgroundColor = AskStyle.answerFill(isPicked: state.isPicked, isHighlighted: isHighlighted, on: state.surface, state.colors)
    }

    fileprivate func applyAccessibility() {
        guard let option, let state = shown else { return }
        accessibilityIdentifier = "ask.option.\(option.value)"
        accessibilityLabel = [option.spoken, imageView.trouble?.words].compactMap(\.self).joined(separator: ". ")
        let selected = state.isPicked ? "Selected" : "Not selected"
        accessibilityValue = state.isMultiSelect ? "\(selected), multi-select" : selected
        accessibilityTraits = state.isPicked ? [.button, .selected] : [.button]
        accessibilityHint = state.style == .tap ? "Sends this answer" : nil
        accessibilityCustomActions = option.opensLarge
            ? [UIAccessibilityCustomAction(name: option.file?.isImage == true ? "See it large" : "View details") { [weak self] _ in
                self?.onOpen?()
                return true
            }]
            : nil
    }
}

extension AskOption {
    /// Whether it has a file or a page of its own to open.
    var opensLarge: Bool { file != nil || detailMarkdown != nil }

    static let recommendedTitle = "Recommended"

    /// "Recommended · Reads best when small": the first word plain, the reason quiet.
    @MainActor
    func reasonLine(font: UIFont, colors: ComposerThemeColors, isPicked: Bool) -> NSAttributedString? {
        let text = NSMutableAttributedString()
        if recommended {
            text.append(NSAttributedString(string: Self.recommendedTitle, attributes: [.font: font, .foregroundColor: AskStyle.text(colors)]))
        }
        if let reason {
            text.append(NSAttributedString(
                string: (recommended ? " \u{00B7} " : "") + reason,
                attributes: [.font: font, .foregroundColor: AskStyle.reasonColor(isPicked: isPicked, colors)]
            ))
        }
        return text.length == 0 ? nil : text
    }

    /// What VoiceOver says of it: all its row or tile shows.
    var spoken: String {
        [label, recommended ? Self.recommendedTitle : nil, reason, file.flatMap { $0.isImage ? nil : $0.about }]
            .compactMap(\.self).joined(separator: ". ")
    }
}

/// The circle (one pick) or box (any number) in front of an answer that Send sends.
final class AskMarkView: UIView {
    private let checkView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        checkView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        checkView.image = .icon(.actionPicked)
        checkView.contentMode = .center
        checkView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(checkView)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: AskStyle.markSide),
            heightAnchor.constraint(equalToConstant: AskStyle.markSide),
            checkView.centerXAnchor.constraint(equalTo: centerXAnchor),
            checkView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(isPicked: Bool, isSquare: Bool, colors: ComposerThemeColors) {
        AskStyle.mark(self, isPicked: isPicked, isSquare: isSquare, colors)
        checkView.isHidden = !isPicked
        checkView.tintColor = AskStyle.onBlue(colors)
    }
}

/// One option as a full-width row whose height follows its words:
///
/// ```
/// ┌──────────────────────────────────────┐
/// │ ◯  ▣  Written plan                   │ mark, and the file's picture or sign
/// │       Recommended · Every bed in it  │
/// │       Document · spring-plan.md      │ a file that is no picture
/// │       View details ›                 │ opens the file or the option's page
/// └──────────────────────────────────────┘
/// ```
final class AskOptionChoiceRowView: AskOptionControl {
    private let density: AskOptionDensity
    private let mark = AskMarkView()
    private let markSlot = UIView()
    private let imageSlot = UIView()
    private let titleLabel = UILabel()
    private let reasonLabel = UILabel()
    private let fileLabel = UILabel()
    private let openLabel = UILabel()
    private let openRow = UIView()
    private let arrowView = UIImageView()
    private let arrowSlot = UIView()
    private let openButton = UIButton(type: .custom)
    private var markCenter: NSLayoutConstraint?
    private let imageHeight: NSLayoutConstraint

    init(density: AskOptionDensity) {
        self.density = density
        imageHeight = imageSlot.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
        super.init(frame: .zero)
        let texts = [titleLabel, reasonLabel, fileLabel, openLabel]
        for label in texts {
            label.numberOfLines = 0
            label.setContentCompressionResistancePriority(.required, for: .vertical)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        imageView.layer.cornerRadius = AskStyle.imageCorner
        imageView.layer.cornerCurve = .continuous
        imageView.onTrouble = { [weak self] _ in
            self?.applyFileLine()
            self?.applyAccessibility()
        }
        arrowView.contentMode = .center

        openRow.addSubview(openLabel)
        let textStack = UIStackView(arrangedSubviews: [titleLabel, reasonLabel, fileLabel, openRow])
        textStack.axis = .vertical
        textStack.setCustomSpacing(2, after: fileLabel)
        let textSlot = UIView()
        textSlot.addSubview(textStack)
        markSlot.addSubview(mark)
        imageSlot.addSubview(imageView)
        arrowSlot.addSubview(arrowView)
        let row = UIStackView(arrangedSubviews: [markSlot, imageSlot, textSlot, arrowSlot])
        row.alignment = .fill
        row.spacing = AskStyle.rowGap
        row.isUserInteractionEnabled = false
        addSubview(row)
        // Only its touch area, around the link: it asks for no size of its own.
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
            openButton.setContentHuggingPriority(.fittingSizeLevel, for: axis)
            openButton.setContentCompressionResistancePriority(.fittingSizeLevel, for: axis)
        }
        openLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        opens(openButton)
        for button in [imageButton, openButton] { addSubview(button) }
        openButton.configurationUpdateHandler = { [weak self] button in
            self?.openLabel.alpha = button.isHighlighted ? 0.5 : 1
        }
        for view in [row, textStack, mark, imageView, arrowView, openLabel, imageButton, openButton] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        let insets = AskStyle.rowInsets(density)
        let markCenter = mark.centerYAnchor.constraint(equalTo: titleLabel.topAnchor)
        self.markCenter = markCenter
        let hugsText = textStack.topAnchor.constraint(equalTo: textSlot.topAnchor)
        hugsText.priority = .defaultLow
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: density.minimumHeight),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.leading),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.trailing),
            row.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
            textStack.leadingAnchor.constraint(equalTo: textSlot.leadingAnchor),
            textStack.trailingAnchor.constraint(equalTo: textSlot.trailingAnchor),
            textStack.centerYAnchor.constraint(equalTo: textSlot.centerYAnchor),
            textStack.topAnchor.constraint(greaterThanOrEqualTo: textSlot.topAnchor),
            hugsText,
            markCenter,
            mark.leadingAnchor.constraint(equalTo: markSlot.leadingAnchor),
            mark.trailingAnchor.constraint(equalTo: markSlot.trailingAnchor),
            imageView.widthAnchor.constraint(equalToConstant: AskStyle.rowImageSide),
            imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor),
            imageView.leadingAnchor.constraint(equalTo: imageSlot.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: imageSlot.trailingAnchor),
            // The slot's own height, none without a file: a hidden slot still holds the row up.
            imageView.topAnchor.constraint(equalTo: imageSlot.topAnchor, constant: 1),
            imageHeight,
            arrowView.widthAnchor.constraint(equalToConstant: AskStyle.arrowSide),
            arrowView.heightAnchor.constraint(equalToConstant: AskStyle.arrowSide),
            arrowView.leadingAnchor.constraint(equalTo: arrowSlot.leadingAnchor),
            arrowView.trailingAnchor.constraint(equalTo: arrowSlot.trailingAnchor),
            arrowView.centerYAnchor.constraint(equalTo: arrowSlot.centerYAnchor),
            openLabel.leadingAnchor.constraint(equalTo: openRow.leadingAnchor),
            openLabel.trailingAnchor.constraint(lessThanOrEqualTo: openRow.trailingAnchor),
            openLabel.topAnchor.constraint(equalTo: openRow.topAnchor),
            openLabel.bottomAnchor.constraint(equalTo: openRow.bottomAnchor),
            imageButton.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            imageButton.centerYAnchor.constraint(equalTo: imageView.centerYAnchor),
            imageButton.widthAnchor.constraint(equalTo: imageView.widthAnchor, constant: 8),
            imageButton.heightAnchor.constraint(equalTo: imageView.heightAnchor, constant: 8),
            // From just above the link to the row's bottom edge, a little wider than its
            // words; the title and reason above stay the row's.
            openButton.leadingAnchor.constraint(equalTo: openLabel.leadingAnchor, constant: -8),
            openButton.trailingAnchor.constraint(equalTo: openLabel.trailingAnchor, constant: 8),
            openButton.topAnchor.constraint(equalTo: openLabel.topAnchor, constant: -6),
            openButton.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isEnabled: Bool {
        didSet { openButton.isEnabled = isEnabled }
    }

    func apply(option: AskOption, state: AskOptionState) {
        shown = state
        self.option = option
        let colors = state.colors
        titleLabel.font = AskStyle.label(state.style)
        titleLabel.text = option.label
        titleLabel.textColor = AskStyle.labelColor(state.style, colors)
        markCenter?.constant = (titleLabel.font.lineHeight / 2).rounded()
        reasonLabel.attributedText = option.reasonLine(
            font: AskStyle.reason(density), colors: colors, isPicked: state.isPicked
        )
        reasonLabel.setHiddenIfChanged(reasonLabel.attributedText == nil)

        mark.apply(isPicked: state.isPicked, isSquare: state.isMultiSelect, colors: colors)
        markSlot.setHiddenIfChanged(state.style == .tap)
        arrowSlot.setHiddenIfChanged(state.style != .tap)
        AskStyle.arrow(arrowView, colors)

        imageSlot.setHiddenIfChanged(option.file == nil)
        imageHeight.constant = option.file == nil ? 0 : AskStyle.rowImageSide + 1
        imageButton.setHiddenIfChanged(option.file == nil)
        if let file = option.file {
            imageView.apply(file, side: AskStyle.rowImageSide, from: state.access.artifacts, look: AskStyle.preview(colors))
        }
        applyFileLine()
        // A picture opens by itself; its words need no link.
        let links = option.opensLarge && option.file?.isImage != true
        // The label hides with its row: a hidden stack row is squeezed to zero height, and a
        // visible label pinned inside it would hang out of the row.
        for view in [openRow, openLabel, openButton] as [UIView] { view.setHiddenIfChanged(!links) }
        openLabel.text = "View details \u{203A}"
        openLabel.font = AskStyle.reason(density)
        openLabel.textColor = AskStyle.accent(colors)

        AskStyle.answer(layer, isPicked: state.isPicked, colors)
        applyFill()
        applyAccessibility()
    }

    /// Kind, name and size of a file that is no picture, or why a picture isn't there.
    private func applyFileLine() {
        guard let state = shown, let file = option?.file else {
            fileLabel.setHiddenIfChanged(true)
            return
        }
        fileLabel.font = AskStyle.reason(density)
        if let trouble = imageView.trouble {
            fileLabel.text = trouble.canRetry ? "\(trouble.words). Tap the picture to try again." : trouble.words
            fileLabel.textColor = AskStyle.trouble(state.colors)
        } else {
            fileLabel.text = file.kind == .picture ? nil : file.about
            fileLabel.textColor = AskStyle.reasonColor(isPicked: state.isPicked, state.colors)
        }
        fileLabel.setHiddenIfChanged(fileLabel.text == nil)
    }
}

/// One option as a tile: its picture, or a clip's still, over its words. The picture opens it
/// large, everything under it chooses it.
final class AskOptionTileView: AskOptionControl {
    /// Only drawn: the whole picture takes the tap.
    private let expandBadge = UIButton(type: .custom)
    private let mark = AskMarkView()
    private let titleLabel = UILabel()
    private let recommendedLabel = UILabel()
    private let reasonLabel = UILabel()
    private let border = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerRadius = AskStyle.corner
        layer.cornerCurve = .continuous
        for label in [titleLabel, recommendedLabel, reasonLabel] {
            label.numberOfLines = 0
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        recommendedLabel.numberOfLines = 1
        recommendedLabel.adjustsFontSizeToFitWidth = true
        recommendedLabel.minimumScaleFactor = AskStyle.tileShrink
        imageView.hasRoomForWords = true
        imageView.onTrouble = { [weak self] trouble in
            self?.expandBadge.isHidden = trouble != nil
            self?.applyAccessibility()
        }
        AskStyle.badge(expandBadge)
        expandBadge.isUserInteractionEnabled = false
        expandBadge.isAccessibilityElement = false
        border.isUserInteractionEnabled = false

        let texts = UIStackView(arrangedSubviews: [titleLabel, recommendedLabel, reasonLabel])
        texts.axis = .vertical
        texts.isUserInteractionEnabled = false
        for view in [imageView, expandBadge, mark, texts, border, imageButton] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let inset = AskStyle.tileTextInset
        let hugsText = bottomAnchor.constraint(equalTo: texts.bottomAnchor, constant: AskStyle.tileBottom)
        hugsText.priority = .defaultLow
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor),
            expandBadge.widthAnchor.constraint(equalToConstant: AskStyle.badgeSide),
            expandBadge.heightAnchor.constraint(equalToConstant: AskStyle.badgeSide),
            expandBadge.trailingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: -AskStyle.badgeInset),
            expandBadge.bottomAnchor.constraint(equalTo: imageView.bottomAnchor, constant: -AskStyle.badgeInset),
            mark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            mark.topAnchor.constraint(equalTo: imageView.bottomAnchor, constant: inset),
            texts.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            texts.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            texts.topAnchor.constraint(equalTo: mark.bottomAnchor, constant: AskStyle.tileMarkToText),
            bottomAnchor.constraint(greaterThanOrEqualTo: texts.bottomAnchor, constant: AskStyle.tileBottom),
            hugsText,
            border.leadingAnchor.constraint(equalTo: leadingAnchor),
            border.trailingAnchor.constraint(equalTo: trailingAnchor),
            border.topAnchor.constraint(equalTo: topAnchor),
            border.bottomAnchor.constraint(equalTo: bottomAnchor),
            imageButton.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
            imageButton.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
            imageButton.topAnchor.constraint(equalTo: imageView.topAnchor),
            imageButton.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(option: AskOption, width: CGFloat, state: AskOptionState) {
        shown = state
        self.option = option
        let colors = state.colors
        if let file = option.file {
            imageView.apply(file, side: width, from: state.access.artifacts, look: AskStyle.preview(colors))
        }
        mark.apply(isPicked: state.isPicked, isSquare: state.isMultiSelect, colors: colors)
        titleLabel.font = AskStyle.tileLabel()
        titleLabel.text = option.label
        titleLabel.textColor = AskStyle.text(colors)
        recommendedLabel.font = AskStyle.tileRecommended()
        recommendedLabel.text = AskOption.recommendedTitle
        recommendedLabel.textColor = AskStyle.text(colors)
        recommendedLabel.setHiddenIfChanged(!option.recommended)
        reasonLabel.font = AskStyle.tileReason()
        reasonLabel.text = option.reason
        reasonLabel.textColor = AskStyle.reasonColor(isPicked: state.isPicked, colors)
        reasonLabel.setHiddenIfChanged(option.reason == nil)
        AskStyle.answer(border.layer, isPicked: state.isPicked, isImage: true, colors)
        applyFill()
        applyAccessibility()
    }
}

/// A question's answers: tiles side by side for two or three pictures with short words, else
/// rows. Reusable wherever a question is shown; `fit(width:)` before it is measured.
final class AskOptionListView: UIView {
    enum Arrangement: Equatable { case rows, tiles }

    var onTap: ((AskOption) -> Void)?
    var onOpen: ((AskOption) -> Void)?
    /// Behind each answer where no card is; set before `apply`.
    var surface: UIColor?

    private let density: AskOptionDensity
    private let stack = UIStackView()
    private var controls: [AskOptionControl] = []
    private var built: (options: [AskOption], arrangement: Arrangement)?
    private var width: CGFloat = 0
    private var question: AskQuestion?
    private var content: Content?

    private struct Content {
        var picks: Set<String>
        var style: AskAnswerStyle
        var colors: ComposerThemeColors
        var access: MarkdownResourceAccess
        var isEnabled: Bool
    }

    init(density: AskOptionDensity) {
        self.density = density
        super.init(frame: .zero)
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(
        question: AskQuestion,
        picks: Set<String>,
        style: AskAnswerStyle,
        colors: ComposerThemeColors,
        access: MarkdownResourceAccess,
        isEnabled: Bool
    ) {
        self.question = question
        content = Content(picks: picks, style: style, colors: colors, access: access, isEnabled: isEnabled)
        update()
    }

    /// Settles between tiles and rows for this width.
    func fit(width: CGFloat) {
        guard width > 1, abs(width - self.width) > 0.5 else { return }
        self.width = width
        update()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fit(width: bounds.width)
    }

    private func update() {
        guard let question, let content else { return }
        let options = question.options
        let arrangement = Self.arrangement(of: options, width: width, category: traitCollection.preferredContentSizeCategory)
        if built?.options != options || built?.arrangement != arrangement {
            build(options, arrangement)
        }
        let tileWidth = Self.tileWidth(count: options.count, width: width)
        for (control, option) in zip(controls, options) {
            let state = AskOptionState(
                isPicked: content.picks.contains(option.value),
                isMultiSelect: question.multiSelect,
                style: content.style,
                colors: content.colors,
                access: content.access,
                surface: surface
            )
            switch control {
            case let tile as AskOptionTileView: tile.apply(option: option, width: tileWidth, state: state)
            case let row as AskOptionChoiceRowView: row.apply(option: option, state: state)
            default: break
            }
            control.isEnabled = content.isEnabled
        }
    }

    private func build(_ options: [AskOption], _ arrangement: Arrangement) {
        built = (options, arrangement)
        for control in controls { control.removeFromSuperview() }
        stack.axis = arrangement == .tiles ? .horizontal : .vertical
        stack.distribution = arrangement == .tiles ? .fillEqually : .fill
        stack.spacing = arrangement == .tiles ? AskStyle.tileGap : density == .inline ? AskStyle.answerGap : AskStyle.pageAnswerGap
        controls = options.map { option in
            let control: AskOptionControl = arrangement == .tiles ? AskOptionTileView() : AskOptionChoiceRowView(density: density)
            control.onTap = { [weak self] in self?.onTap?(option) }
            control.onOpen = { [weak self] in self?.onOpen?(option) }
            stack.addArrangedSubview(control)
            return control
        }
    }

    // MARK: Tiles or rows

    static func tileWidth(count: Int, width: CGFloat) -> CGFloat {
        (width - AskStyle.tileGap * CGFloat(max(count, 1) - 1)) / CGFloat(max(count, 1))
    }

    /// Two or three pictures stand side by side while each word fits its tile and a label takes
    /// at most two lines there; never at a larger text size than the standard ones.
    static func arrangement(of options: [AskOption], width: CGFloat, category: UIContentSizeCategory) -> Arrangement {
        guard (2...3).contains(options.count), category <= .extraLarge,
              options.allSatisfy({ $0.file?.isImage == true }) else { return .rows }
        let room = tileWidth(count: options.count, width: width) - AskStyle.tileTextInset * 2
        let title = AskStyle.tileLabel(at: category), small = AskStyle.tileReason(at: category)
        func wordsFit(_ text: String, _ font: UIFont, shrink: CGFloat = 1) -> Bool {
            text.split(whereSeparator: \.isWhitespace).allSatisfy {
                (String($0) as NSString).size(withAttributes: [.font: font]).width * shrink <= room
            }
        }
        func lines(_ text: String, _ font: UIFont) -> CGFloat {
            (text as NSString).boundingRect(
                with: CGSize(width: room, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin], attributes: [.font: font], context: nil
            ).height / font.lineHeight
        }
        let fits = options.allSatisfy { option in
            wordsFit(option.label, title)
                && lines(option.label, title) < 2.5
                && (!option.recommended || wordsFit(AskOption.recommendedTitle, AskStyle.tileRecommended(at: category), shrink: AskStyle.tileShrink))
                && wordsFit(option.reason ?? "", small)
        }
        return fits ? .tiles : .rows
    }
}
