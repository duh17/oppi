import UIKit

/// UIView wrapper that drives a `GameOfLifeLayer` with a repeating Timer.
///
/// Lifecycle:
/// - Animation starts when the view moves to a window.
/// - Animation pauses when the view leaves its window (battery-safe).
/// - Timer fires every 160ms.
final class GameOfLifeUIView: UIView {

    // MARK: - Configuration

    /// Tick interval in seconds.
    static let tickInterval: TimeInterval = 0.16

    /// Grid dimension.
    let gridSize: Int

    /// Fill color for live cells.
    var tintUIColor: UIColor = .label {
        didSet { golLayer.tintCGColor = tintUIColor.cgColor }
    }

    // MARK: - State

    private let golLayer: GameOfLifeLayer
    nonisolated(unsafe) private var timer: Timer?
    /// This spinner has started once: one open of the Game of Life spinner,
    /// however often it pauses and resumes.
    private var recordedOpen = false

    // MARK: - Init

    init(gridSize: Int = 6) {
        self.gridSize = gridSize
        self.golLayer = GameOfLifeLayer(gridSize: gridSize)
        super.init(frame: .zero)
        layer.addSublayer(golLayer)
        isOpaque = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not supported") }

    deinit {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        golLayer.frame = bounds
        golLayer.contentsScale = traitCollection.displayScale
        CATransaction.commit()
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }

    // MARK: - Window Lifecycle

    override var isHidden: Bool {
        didSet { updateAnimationRunning() }
    }

    /// Holds the current frame still, for Reduce Motion: `WorkingSpinnerUIView` sets it.
    var isFrozen = false {
        didSet { updateAnimationRunning() }
    }

    /// Whether frames advance now: in a window, shown, and not frozen.
    var isTicking: Bool { timer != nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateAnimationRunning()
    }

    private func updateAnimationRunning() {
        if window != nil, !isHidden, !isFrozen {
            startAnimation()
        } else {
            stopAnimation()
        }
    }

    // MARK: - Animation

    private func startAnimation() {
        guard timer == nil else { return }
        if !recordedOpen {
            recordedOpen = true
            Telemetry.record(AppFeatureOpen(feature: .gameOfLifeSpinner))
        }
        timer = Timer.scheduledTimer(
            timeInterval: Self.tickInterval,
            target: self,
            selector: #selector(handleTimerTick),
            userInfo: nil,
            repeats: true
        )
    }

    private func stopAnimation() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func handleTimerTick() {
        timerFired()
    }

    private func timerFired() {
        golLayer.tick()
        golLayer.setNeedsDisplay()
    }
}
