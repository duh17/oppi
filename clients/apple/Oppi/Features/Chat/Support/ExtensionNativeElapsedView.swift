import UIKit

/// The one clock every native elapsed count shares: a 1 Hz timer that runs while at least one count
/// is in a window, and is gone when none is. Nothing a count shows crosses the wire after the first
/// frame, so a live timer costs the server no traffic.
///
/// A `Timer`, not a display link: a count that changes once a second is no animation, and a
/// tolerant timer lets the system coalesce its wakeups. A suspended app's run loop does not run,
/// so the clock costs nothing in the background, and the first tick after it returns repaints.
@MainActor
final class ElapsedLabelTicker: NSObject {
    static let shared = ElapsedLabelTicker()

    private let labels = NSHashTable<ExtensionNativeElapsedView>.weakObjects()
    private var timer: Timer?

    /// Whether the clock is running: it exists only while a count is attached to a window.
    var isRunning: Bool { timer != nil }

    func attach(_ label: ExtensionNativeElapsedView) {
        labels.add(label)
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        timer.tolerance = 0.1
        // `.common`, so the count keeps moving while the timeline scrolls.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func detach(_ label: ExtensionNativeElapsedView) {
        labels.remove(label)
        if labels.allObjects.isEmpty { stop() }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func tick() {
        let attached = labels.allObjects
        guard !attached.isEmpty else {
            stop()
            return
        }
        let now = Date()
        for label in attached { label.refresh(at: now) }
    }
}

/// A native activity row's count from its `since` (`ElapsedCount`, short form), in digits that keep
/// their width so the line does not shift as they change. It ticks only while in a window, through
/// the shared ``ElapsedLabelTicker``.
final class ExtensionNativeElapsedView: UIView {
    /// What VoiceOver calls the element. The count is the value, so the name stays put as the count
    /// moves.
    static let spokenName = String(localized: "Elapsed time")

    private let label = UILabel()
    private var start: Date?

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        // A count never wraps or gives way to the words beside it; they take what it leaves.
        setContentCompressionResistancePriority(.required, for: .horizontal)
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityLabel = Self.spokenName
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Counts from `since` (epoch milliseconds) in the caller's font and colour.
    func apply(since: Double, font: UIFont, color: UIColor) {
        start = ElapsedCount.start(epochMilliseconds: since)
        label.font = font
        label.textColor = color
        refresh(at: Date())
    }

    /// Read when VoiceOver lands on the element, so it speaks the count as it stands then. The
    /// tick posts nothing, so nobody hears it change every second.
    override var accessibilityValue: String? {
        get { start.map { ElapsedCount.spokenText(since: $0, at: Date()) } }
        set { super.accessibilityValue = newValue }
    }

    /// Repaint for `now`.
    func refresh(at now: Date) {
        guard let start else { return }
        let text = ElapsedCount.text(since: start, at: now, short: true)
        if label.text != text {
            label.text = text
            invalidateIntrinsicContentSize()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            ElapsedLabelTicker.shared.detach(self)
        } else {
            refresh(at: Date())
            ElapsedLabelTicker.shared.attach(self)
        }
    }

    override var intrinsicContentSize: CGSize { label.intrinsicContentSize }
}
