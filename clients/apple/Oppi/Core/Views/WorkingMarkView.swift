import UIKit

/// The "agent is working" icon wherever a surface marks running work: the
/// workspace sidebar, extension panels (activity rows, a widget pill,
/// `working` surface icons), script calls, the terminal's program status, and
/// schedules. The focused chat's working row and its jump-to-bottom button
/// keep `WorkingSpinnerUIView`. Session rows, pinned or not, say "Working" in
/// words instead.
///
/// The `statusRunning` icon role, in the theme's accent blue. Outside a chat it
/// is Apple's art and never animates. A chat's mark (`inChat`: its extension
/// pills and Jobs drawer, script calls and terminal glyph) draws the chat's
/// Sketch art, an open arc that spins while it is shown in a window, unless
/// Reduce Motion is on.
///
/// The view is as wide and tall as `textStyle`'s line, so it stands in for a
/// word on that line without changing the line's height, and the symbol
/// follows Dynamic Type. It is not an accessibility element; the element that
/// contains it speaks `spokenLabel`.
final class WorkingMarkView: UIImageView {
    /// What VoiceOver says for a working agent wherever this mark shows.
    static let spokenLabel = String(localized: "Working")
    /// The text style whose line height the mark matches.
    var textStyle: UIFont.TextStyle {
        didSet {
            guard textStyle != oldValue else { return }
            applySymbolConfiguration()
            invalidateIntrinsicContentSize()
        }
    }

    /// The stroke weight, for a mark beside bold symbols (a strip pill's icons) that would read faint at regular.
    var symbolWeight: UIImage.SymbolWeight = .unspecified {
        didSet { applySymbolConfiguration() }
    }

    /// The mark's side: the line height of its text style at this view's text size.
    var side: CGFloat {
        ceil(UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traitCollection).lineHeight)
    }

    /// Draws the chat's art and spins; a view reused inside and outside a chat (an activity row) sets it per use.
    var inChat: Bool {
        didSet {
            guard inChat != oldValue else { return }
            image = Self.image(inChat: inChat)
            invalidateIntrinsicContentSize()
            updateMotion()
        }
    }

    override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            updateMotion()
        }
    }

    private var isSpinning = false

    init(textStyle: UIFont.TextStyle, inChat: Bool = false) {
        self.textStyle = textStyle
        self.inChat = inChat
        super.init(image: Self.image(inChat: inChat))
        applySymbolConfiguration()
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityLabel = Self.spokenLabel
        contentMode = .center
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: Self, _) in
            view.invalidateIntrinsicContentSize()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateMotion),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )
    }

    private func applySymbolConfiguration() {
        preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: textStyle)
            .applying(UIImage.SymbolConfiguration(weight: symbolWeight))
    }

    private static func image(inChat: Bool) -> UIImage {
        inChat ? .chatIcon(.statusRunning) : .icon(.statusRunning)
    }

    /// The Sketch symbol's alignment insets come from its text baseline; the chat's mark is a square box the
    /// size of its line, so Auto Layout places the whole frame, and a capped slot holds all of it.
    override var alignmentRectInsets: UIEdgeInsets {
        inChat ? .zero : super.alignmentRectInsets
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateMotion()
    }

    /// Starts or stops the spin only when whether it should run changes, so a row that reapplies keeps it turning.
    @objc private func updateMotion() {
        let spins = inChat && window != nil && !isHidden && !UIAccessibility.isReduceMotionEnabled
        guard spins != isSpinning else { return }
        isSpinning = spins
        runChatMotion(spins ? .spin : .none)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize {
        CGSize(width: side, height: side)
    }

    /// Draws in `palette`'s accent blue.
    func apply(palette: ThemePalette) {
        tintColor = palette.ui.blue
    }
}
