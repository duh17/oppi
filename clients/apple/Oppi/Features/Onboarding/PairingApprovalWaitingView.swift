import UIKit

/// Waiting chrome while another paired device approves this enrollment:
/// a spinner, the message, the host asked, the request's code when the server
/// sent one, a countdown, and Cancel when `onCancel` is set.
/// The countdown ticks from `show(_:)` while the view is visible in a
/// window. The app-level cover and the SSH setup list row both host this view.
@MainActor
final class PairingApprovalWaitingView: UIView {
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let messageLabel = UILabel()
    private let hostLabel = UILabel()
    private let codeLabel = UILabel()
    private let countdownLabel = UILabel()
    private let cancelButton = UIButton(configuration: .plain())
    private var expiresAt: Int64 = 0
    private var timer: Timer?

    var onCancel: (() -> Void)? {
        didSet { cancelButton.isHidden = onCancel == nil }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "pairing.waiting"

        spinner.startAnimating()

        messageLabel.font = .scaled(.headline, .semibold)
        messageLabel.adjustsFontForContentSizeCategory = true
        messageLabel.numberOfLines = 0
        messageLabel.textAlignment = .center
        messageLabel.accessibilityIdentifier = "pairing.waiting.message"

        // One line whatever its length; both ends of a host say whose it is.
        hostLabel.font = .scaled(.subheadline)
        hostLabel.adjustsFontForContentSizeCategory = true
        hostLabel.lineBreakMode = .byTruncatingMiddle
        hostLabel.textAlignment = .center
        hostLabel.accessibilityIdentifier = "pairing.waiting.host"

        codeLabel.font = .scaled(.largeTitle, .bold, monospacedDigits: true)
        codeLabel.adjustsFontForContentSizeCategory = true
        codeLabel.numberOfLines = 0
        codeLabel.textAlignment = .center
        codeLabel.accessibilityIdentifier = "pairing.waiting.code"

        countdownLabel.font = .scaled(.subheadline, monospacedDigits: true)
        countdownLabel.adjustsFontForContentSizeCategory = true
        countdownLabel.numberOfLines = 0
        countdownLabel.textAlignment = .center
        countdownLabel.accessibilityIdentifier = "pairing.waiting.countdown"

        cancelButton.configuration?.title = String(localized: "Cancel")
        cancelButton.accessibilityIdentifier = "pairing.waiting.cancel"
        cancelButton.isHidden = true
        cancelButton.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .primaryActionTriggered)

        let stack = UIStackView(arrangedSubviews: [spinner, messageLabel, hostLabel, codeLabel, countdownLabel, cancelButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
        ])
        show(nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The present request's wait; `nil` ends the countdown and forgets the code.
    func show(_ wait: PairingWait?) {
        expiresAt = wait?.expiresAt ?? 0
        let code = wait?.approvalCode
        messageLabel.text = code == nil
            ? String(localized: "Waiting for approval on your other device")
            : String(localized: "Say yes on your computer or on your other device only if it shows this code.")
        hostLabel.text = wait?.host
        hostLabel.isHidden = wait == nil
        codeLabel.text = code.map(Self.grouped)
        codeLabel.accessibilityLabel = code.map { String(localized: "Code \(Self.spoken($0))") }
        codeLabel.isHidden = code == nil
        tick()
        updateTimer()
    }

    override var isHidden: Bool {
        didSet { updateTimer() }
    }

    func apply(colors: ComposerThemeColors) {
        spinner.color = colors.comment
        messageLabel.textColor = colors.fg
        hostLabel.textColor = colors.comment
        codeLabel.textColor = colors.fg
        countdownLabel.textColor = colors.comment
        cancelButton.configuration?.baseForegroundColor = colors.blue
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateTimer()
    }

    /// Ticks only between `show(_:)` and being hidden or removed.
    private func updateTimer() {
        let ticks = expiresAt > 0 && !isHidden && window != nil
        guard ticks != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard ticks else { return }
        tick()
        // Common modes, so the countdown keeps ticking while a scroll tracks.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        countdownLabel.text = Self.countdown(until: expiresAt, now: Date())
    }

    /// "482913" as "482 913". A line can break between groups.
    nonisolated private static func grouped(_ code: String) -> String {
        code.enumerated().map { $0 > 0 && $0.isMultiple(of: 3) ? " \($1)" : String($1) }.joined()
    }

    /// "4 8 2 9 1 3", which VoiceOver reads digit by digit instead of as a number.
    nonisolated private static func spoken(_ code: String) -> String {
        code.map(String.init).joined(separator: " ")
    }

    static func countdown(until expiresAt: Int64, now: Date) -> String {
        let remaining = max(0, TimeInterval(expiresAt) / 1_000 - now.timeIntervalSince1970)
        let seconds = Int(remaining.rounded(.down))
        let minutes = seconds / 60
        let remainder = seconds % 60
        if minutes > 0 {
            return "Expires in \(minutes):\(String(format: "%02d", remainder))"
        }
        return "Expires in \(remainder)s"
    }
}

/// An invite waiting for approval on the user's other device covers the app,
/// sheets included (`AppRootViewController` gives it its own window). A device
/// paired with that server already may be the only one that can say yes: the approval sheet
/// for this very request, and for no other, opens over this page.
@MainActor
final class PairingWaitCoverViewController: UIViewController {
    private var wait: PairingWait
    private let onCancel: () -> Void
    private let waiting = PairingApprovalWaitingView()
    var approvals: PairingApprovalPresentation?

    init(wait: PairingWait, onCancel: @escaping () -> Void) {
        self.wait = wait
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Shows a newer state of the same request, so that a sheet over this page stays. False when
    /// `next` is another request, which needs a page of its own.
    func apply(_ next: PairingWait) -> Bool {
        guard let approvalId = next.approvalId, approvalId == wait.approvalId, next.serverId == wait.serverId else { return false }
        wait = next
        waiting.show(next)
        return true
    }

    /// The App Lock cover is above this window: VoiceOver reads only the cover
    /// while the app is locked, from the first moment of a wait that starts then.
    override func updateProperties() {
        super.updateProperties()
        view.accessibilityElementsHidden = AppLockService.shared.isLocked
        // The sheet over this page as well.
        view.window?.accessibilityElementsHidden = AppLockService.shared.isLocked
        approvals?.update()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        approvals?.anchorDidAppear()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let palette = ThemeRuntimeState.currentPalette()
        view.backgroundColor = palette.ui.bg
        waiting.translatesAutoresizingMaskIntoConstraints = false
        waiting.apply(colors: ComposerThemeColors(palette: palette))
        waiting.onCancel = onCancel
        waiting.show(wait)
        // Centered, and scrolling once large text outgrows the screen, so Cancel stays reachable.
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .always
        scroll.addSubview(waiting)
        view.addSubview(scroll)
        let margins = view.layoutMarginsGuide
        let content = scroll.contentLayoutGuide
        let fits = content.heightAnchor.constraint(equalTo: scroll.safeAreaLayoutGuide.heightAnchor)
        fits.priority = .defaultLow
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.widthAnchor.constraint(equalTo: scroll.safeAreaLayoutGuide.widthAnchor),
            content.heightAnchor.constraint(greaterThanOrEqualTo: scroll.safeAreaLayoutGuide.heightAnchor),
            fits,
            waiting.topAnchor.constraint(greaterThanOrEqualTo: content.topAnchor),
            waiting.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
            waiting.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            waiting.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            waiting.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        ])
    }
}
