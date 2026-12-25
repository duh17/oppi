import UIKit

/// The chat a page was opened from, in one line under the bar while the page covers it: its name, and whether its agent
/// works or has answered. A tap goes back to it.
final class ThingChatLine: UIControl {
    /// What the line says of a chat.
    struct Content: Equatable {
        let name: String
        var says: Says?
    }

    enum Says: Equatable {
        case working, needsYou, failed, answered

        var words: String {
            switch self {
            case .working: ServerPlaceWords.mark(.working)
            case .needsYou: ServerPlaceWords.mark(.needsYou)
            case .failed: ServerPlaceWords.mark(.failed)
            case .answered: String(localized: "Answered")
            }
        }

        /// Nil for a chat at rest. `hasWorked`: its agent has worked since the page came over it, so how that ended is
        /// news. `isListed`: only the list's row is known of it; else that row may still say what he has seen there.
        init?(_ status: SessionStatusKind, works: Bool, hasWorked: Bool, isListed: Bool) {
            switch status {
            case .needsApproval, .question, .signIn: self = .needsYou
            case _ where works: self = .working
            case .error where hasWorked || isListed: self = .failed
            case .done where isListed: self = .answered
            case .stopped: return nil
            case _ where hasWorked: self = .answered
            default: return nil
            }
        }

        fileprivate var status: SessionStatusKind {
            switch self {
            case .working: .working
            case .needsYou: .question
            case .failed: .error
            case .answered: .done
            }
        }
    }

    private let icon = UIImageView(image: .icon(.entitySession))
    private let name = UILabel()
    private let says = UILabel()
    private let hairline = UIView()
    /// Beside each other; under each other at the largest text sizes, where the state would leave the name no room.
    private lazy var words = UIStackView(arrangedSubviews: [name, says])

    init() {
        super.init(frame: .zero)
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        name.font = .scaled(.footnote, .semibold)
        says.font = .scaled(.footnote, .semibold)
        says.isHidden = true
        for label in [name, says] { label.adjustsFontForContentSizeCategory = true }
        for view in [icon, says] as [UIView] {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let row = UIStackView(arrangedSubviews: [icon, words])
        row.alignment = .center
        row.spacing = 8
        row.isUserInteractionEnabled = false
        for view in [row, hairline] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            row.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 20),
            row.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -20),
            hairline.heightAnchor.constraint(equalToConstant: 1 / UITraitCollection.current.displayScale),
            hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor), hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "thing.chatLine"
        accessibilityHint = String(localized: "Goes back to the chat")
        stackWords()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (line: Self, _) in
            line.stackWords()
            line.superview?.setNeedsLayout()
        }
    }

    private func stackWords() {
        let isLarge = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        words.axis = isLarge ? .vertical : .horizontal
        words.alignment = isLarge ? .leading : .center
        words.spacing = isLarge ? 0 : 8
    }

    /// As high as its text, and never less than a finger needs.
    func height(for width: CGFloat) -> CGFloat {
        let fitting = systemLayoutSizeFitting(
            CGSize(width: width, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
        return max(44, fitting.height.rounded(.up))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ content: Content, theme: ThemeID) {
        let style = SessionRowStyle.for(theme), palette = theme.palette
        backgroundColor = palette.ui.bg
        hairline.backgroundColor = palette.ui.comment.withAlphaComponent(0.25)
        icon.tintColor = palette.ui.comment
        name.textColor = palette.ui.fg
        if name.text != content.name { name.text = content.name }
        if says.text != content.says?.words {
            says.text = content.says?.words
            says.isHidden = content.says == nil
            superview?.setNeedsLayout()
        }
        says.textColor = content.says.map { style.tint($0.status) }
        accessibilityLabel = content.name
        accessibilityValue = content.says?.words
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }
}
