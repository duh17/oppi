import UIKit

/// A few words over whatever the window shows, a sheet too, that go by themselves: a link that opened nothing.
/// It takes the timing, the touch hold and the Dismiss control every transient notice has (`NoticeDismissTimer`,
/// `NoticeChrome`). A newer one takes its place.
@MainActor
final class BriefNoticePresenter {
    private var shown: BriefNoticeView?
    private var hold: NoticeTouchHold?
    private lazy var timer = NoticeDismissTimer<String>(environment: environment) { [weak self] _ in self?.close() }
    private let environment: NoticeTimerEnvironment
    private static let key = "brief"

    init(environment: NoticeTimerEnvironment = NoticeTimerEnvironment()) {
        self.environment = environment
    }

    func show(_ message: String, in window: UIWindow) {
        remove()
        let view = BriefNoticeView(message: message, palette: ThemeRuntimeState.currentPalette()) { [weak self] in self?.close() }
        window.addSubview(view)
        let width = view.widthAnchor.constraint(equalTo: window.safeAreaLayoutGuide.widthAnchor, constant: -32)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: window.safeAreaLayoutGuide.centerXAnchor),
            width,
            view.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            // Under the bar, where neither the composer nor the keyboard is.
            view.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 60),
        ])
        hold = NoticeTouchHold(view: view) { [weak self] in self?.timer.setPaused($0, for: Self.key) }
        shown = view
        view.alpha = 0
        UIView.animate(withDuration: 0.2) { view.alpha = 1 }
        timer.start(Self.key, message: message, keepsUntilDismissed: true, announcement: message)
    }

    private func close() {
        guard let view = shown else { return }
        timer.cancel(Self.key)
        shown = nil
        hold = nil
        UIView.animate(withDuration: 0.2) { view.alpha = 0 } completion: { _ in view.removeFromSuperview() }
    }

    private func remove() {
        timer.cancel(Self.key)
        shown?.removeFromSuperview()
        shown = nil
        hold = nil
    }
}

private final class BriefNoticeView: UIView {
    init(message: String, palette: ThemePalette, onDismiss: @escaping () -> Void) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        accessibilityIdentifier = "notice.brief"
        let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        glass.cornerConfiguration = .corners(radius: 16)
        glass.clipsToBounds = true
        // The words stay readable over the document's own.
        glass.contentView.backgroundColor = palette.ui.bgHighlight.withAlphaComponent(0.85)
        let label = UILabel()
        label.text = message
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.textColor = palette.ui.fg
        label.accessibilityIdentifier = "notice.brief.text"
        let text = NoticeChrome.cappedMessage(label)
        let dismiss = NoticeChrome.dismissButton(identifier: "notice.brief.dismiss", action: onDismiss)
        dismiss.tintColor = palette.ui.fgDim
        let row = UIStackView(arrangedSubviews: [text, dismiss])
        row.alignment = .center
        row.spacing = 4
        for (view, parent) in [(glass, self), (row, glass.contentView)] as [(UIView, UIView)] {
            view.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(view)
        }
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
