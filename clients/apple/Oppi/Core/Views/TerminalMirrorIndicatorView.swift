import UIKit

struct TerminalMirrorIndicatorPresentation: Equatable {
    /// The mirrored host's name (`mirror.host`), drawn in place of the terminal
    /// glyph; nil for a terminal Pi.
    let hostName: String?
    let accessibilityLabel: String
    let color: UIColor
    let isAnimated: Bool

    init?(session: Session?) {
        guard let session else { return nil }
        self.init(session: session)
    }

    init?(session: Session) {
        guard session.runtime == .piTui else { return nil }

        hostName = session.mirror?.host?.name
        let subject = hostName ?? "pi-tui"
        if session.mirror?.status == "connected" {
            accessibilityLabel = "\(subject) live"
            color = ThemeRuntimeState.currentPalette().green
            isAnimated = true
        } else {
            accessibilityLabel = "\(subject) offline"
            color = ThemeRuntimeState.currentPalette().comment
            isAnimated = false
        }
    }
}

/// The pi-tui mirror mark: a terminal glyph, or the mirrored host's name on a
/// capsule, green and breathing while the mirror is live (unless Reduce Motion
/// is on), gray while it is offline. Session rows and the chat title draw it.
final class TerminalMirrorIndicatorUIView: UIStackView {
    static let size = CGSize(width: 18, height: 16)
    /// The widest a host's name draws; a longer one truncates at its tail.
    static let hostBadgeMaxWidth: CGFloat = 120
    /// The narrowest a tight row truncates a host's name to before the session title gives way.
    static let hostBadgeMinWidth: CGFloat = 48

    private let glyph = UIImageView()
    private let hostBadge = InsetLabel(insets: UIEdgeInsets(top: 1, left: 6, bottom: 1, right: 6), capsule: true)
    private var isAnimated = false

    init() {
        super.init(frame: .zero)
        axis = .horizontal
        alignment = .center
        isAccessibilityElement = true
        translatesAutoresizingMaskIntoConstraints = false
        glyph.contentMode = .right
        glyph.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            glyph.widthAnchor.constraint(equalToConstant: Self.size.width),
            glyph.heightAnchor.constraint(equalToConstant: Self.size.height),
        ])
        hostBadge.font = UIFont.scaled(.caption2, .medium)
        hostBadge.lineBreakMode = .byTruncatingTail
        // Below the session title's `.defaultLow`, so a tight row truncates the host name
        // first, down to a floor held just above the title so the badge never vanishes.
        hostBadge.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        let floor = hostBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.hostBadgeMinWidth)
        floor.priority = .defaultLow + 1
        NSLayoutConstraint.activate([
            hostBadge.widthAnchor.constraint(lessThanOrEqualToConstant: Self.hostBadgeMaxWidth),
            floor,
        ])
        hostBadge.isHidden = true
        addArrangedSubview(glyph)
        addArrangedSubview(hostBadge)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(_ presentation: TerminalMirrorIndicatorPresentation) {
        if let hostName = presentation.hostName {
            hostBadge.text = hostName
            hostBadge.textColor = presentation.color
            hostBadge.backgroundColor = presentation.color.withAlphaComponent(0.14)
            glyph.image = nil
        } else {
            glyph.image = .scaledSymbol("terminal.fill", style: .caption2, weight: .semibold)
            glyph.tintColor = presentation.color
        }
        glyph.setHiddenIfChanged(presentation.hostName != nil)
        hostBadge.setHiddenIfChanged(presentation.hostName == nil)
        accessibilityLabel = presentation.accessibilityLabel
        isAnimated = presentation.isAnimated
        updateBreathing()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateBreathing()
    }

    /// A running breath keeps going across reapplies, so frequent updates do not restart it.
    private func updateBreathing() {
        let breathes = isAnimated && !UIAccessibility.isReduceMotionEnabled && window != nil
        if breathes, layer.animation(forKey: "breathing") != nil { return }
        layer.removeAnimation(forKey: "breathing")
        guard breathes else {
            alpha = 0.88
            return
        }
        alpha = 0.90
        let breathing = CABasicAnimation(keyPath: "opacity")
        breathing.fromValue = 0.90
        breathing.toValue = 0.98
        breathing.duration = 2.4
        breathing.autoreverses = true
        breathing.repeatCount = .infinity
        breathing.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(breathing, forKey: "breathing")
    }
}
